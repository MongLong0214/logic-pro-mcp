import CryptoKit
import Foundation
import MCP

enum ResourceCacheKey: Hashable, Sendable {
    case document
    case project
    case tracks
    case transport
    case mixer
    case markers
    case regions
    case mcu
}

actor ResourceSubscriptionRegistry {
    private struct Subscription {
        let id = UUID()
        var ready = false
        var hash: String?
    }
    private var subscriptions: [String: Subscription] = [:]

    func subscribe(uri: String, baseline: (@Sendable () async throws -> ReadResource.Result)? = nil) async throws {
        guard ResourceSubscriptionCatalog.isSubscribable(uri) else {
            throw MCPError.invalidParams("No publisher for \(uri). Use resources/read instead.")
        }
        guard subscriptions[uri] == nil else { return }
        var entry = Subscription()
        subscriptions[uri] = entry
        if let baseline, let result = try? await baseline() {
            entry.hash = try? ResourceContentHasher.hash(result)
        }
        // A slow baseline must not revive a subscription removed during the read.
        guard subscriptions[uri]?.id == entry.id else { return }
        entry.ready = true
        subscriptions[uri] = entry
    }

    func unsubscribe(uri: String) throws {
        guard ResourceSubscriptionCatalog.isSubscribable(uri) else {
            throw MCPError.invalidParams("No publisher for \(uri). Use resources/read instead.")
        }
        subscriptions[uri] = nil
    }

    func contains(uri: String) -> Bool {
        subscriptions[uri]?.ready == true
    }

    func subscribedURIs() -> Set<String> {
        Set(subscriptions.keys.filter { contains(uri: $0) })
    }

    func identifier(for uri: String) -> UUID? {
        contains(uri: uri) ? subscriptions[uri]?.id : nil
    }

    func changed(uri: String, id: UUID, hash: String) -> Bool {
        guard subscriptions[uri]?.id == id, subscriptions[uri]?.hash != hash else { return false }
        subscriptions[uri]?.hash = hash
        return true
    }

    func clear() {
        subscriptions.removeAll()
    }
}

enum ResourceSubscriptionCatalog {
    static let cacheKeyFanout: [ResourceCacheKey: [String]] = [
        .document: [
            "logic://project/info",
            "logic://tracks",
            "logic://mixer",
            "logic://markers",
            "logic://project/audit",
            "logic://project/cleanup-plan",
        ],
        .project: [
            "logic://project/info",
            "logic://project/audit",
            "logic://project/cleanup-plan",
        ],
        .tracks: [
            "logic://tracks",
            "logic://tracks/{index}",
            "logic://project/info",
            "logic://project/audit",
            "logic://project/cleanup-plan",
        ],
        .transport: [
            "logic://transport/state",
            "logic://project/info",
            "logic://project/audit",
            "logic://project/cleanup-plan",
        ],
        .mixer: [
            "logic://mixer",
            "logic://mixer/{strip}",
            "logic://project/audit",
            "logic://project/cleanup-plan",
        ],
        .markers: [
            "logic://markers",
            "logic://project/audit",
        ],
        .regions: [
            "logic://tracks/{index}/regions",
            "logic://project/audit",
        ],
        .mcu: [
            "logic://mcu/state",
            "logic://mixer",
        ],
    ]

    private static let published = Set(cacheKeyFanout.filter { key, _ in
        key != .mcu && key != .regions
    }.values.flatMap { $0 })

    static func isSubscribable(_ uri: String) -> Bool {
        guard !uri.isEmpty, !uri.contains("{"), !uri.contains("}"), !uri.contains("?") else { return false }
        if uri.hasPrefix("logic://tracks/") || uri.hasPrefix("logic://mixer/") {
            guard let suffix = uri.split(separator: "/").last, let index = Int(suffix), index >= 0 else { return false }
        }
        return WorkflowSkillCatalog.resourceRefResolves(uri,
            staticURIs: published.filter { !$0.contains("{") },
            templateURIs: published.filter { $0.contains("{") })
    }

    static func affectedSubscribedURIs(cacheKeys: [ResourceCacheKey], subscribedURIs: Set<String>) -> [String] {
        let fanout = Set(cacheKeys.flatMap { cacheKeyFanout[$0] ?? [] })
        let affected = subscribedURIs.filter { uri in
            fanout.contains(uri) || fanout.contains { template in
                WorkflowSkillCatalog.refMatchesTemplate(uri, template: template)
            }
        }
        return affected.sorted()
    }
}

enum ResourceContentHasher {
    private static let volatileKeys: Set<String> = [
        "lastUpdated", "snapshot_id",
        "generated_at",
        "fetched_at",
        "cache_age_sec",
        "mcu_last_feedback_age_ms",
    ]

    private static let metadata: Set<String> = [
        "source", "lastSavedAgeSec", "data_source", "osc_echo", "observed_at_unix", "acquisition",
    ]

    static func hash(_ result: ReadResource.Result) throws -> String? {
        guard let text = result.contents.first?.text else { return nil }
        let raw = try JSONSerialization.jsonObject(with: Data(text.utf8))
        if let envelope = raw as? [String: Any], envelope["success"] as? Bool == false { return nil }
        return try stableDataHash(raw)
    }

    static func stableDataHash(fromResourceText text: String) throws -> String {
        try stableDataHash(JSONSerialization.jsonObject(with: Data(text.utf8)))
    }

    private static func stableDataHash(_ raw: Any) throws -> String {
        let stablePayload: Any
        if let object = raw as? [String: Any], let data = object["data"] {
            stablePayload = strippingVolatileKeys(from: data)
        } else {
            stablePayload = strippingVolatileKeys(from: raw)
        }
        let canonical = try JSONSerialization.data(withJSONObject: stablePayload, options: [.sortedKeys])
        let digest = SHA256.hash(data: canonical)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func strippingVolatileKeys(from value: Any, root: Bool = true) -> Any {
        if let object = value as? [String: Any] {
            return object.reduce(into: [String: Any]()) { result, pair in
                guard !volatileKeys.contains(pair.key), !root || !metadata.contains(pair.key) else { return }
                result[pair.key] = strippingVolatileKeys(from: pair.value, root: false)
            }
        }
        if let array = value as? [Any] {
            return array.map { strippingVolatileKeys(from: $0, root: false) }
        }
        return value
    }
}

actor ResourceUpdateNotifier {
    private let registry: ResourceSubscriptionRegistry

    init(registry: ResourceSubscriptionRegistry) {
        self.registry = registry
    }

    @discardableResult
    func publishChangedResources(
        cacheKeys: [ResourceCacheKey],
        cache: StateCache,
        router: ChannelRouter,
        readResource: @Sendable (String, StateCache, ChannelRouter) async throws -> ReadResource.Result = { uri, cache, router in
            try await ResourceHandlers.read(uri: uri, cache: cache, router: router, countsAsAccess: false)
        },
        stopBeforeEachRead: @Sendable () -> Bool = { false },
        notify: @Sendable (String) async throws -> Void
    ) async -> Bool {
        let subscribed = await registry.subscribedURIs()
        guard !subscribed.isEmpty else { return true }

        let uris = ResourceSubscriptionCatalog.affectedSubscribedURIs(
            cacheKeys: cacheKeys,
            subscribedURIs: subscribed
        )
        for uri in uris {
            // #1079 review R3: a resource read is a fresh read of Logic, and the poller's background
            // cycle must not start one once the user is editing text. It reports the stop so the
            // poller can publish these sections later.
            if stopBeforeEachRead() { return false }
            do {
                guard let id = await registry.identifier(for: uri) else { continue }
                let result = try await readResource(uri, cache, router)
                // Editing that began during the read may have cut it short (the help-read guard
                // refuses help reads once it has), so its content is not published.
                if stopBeforeEachRead() { return false }
                guard let hash = try ResourceContentHasher.hash(result) else { continue }
                guard await registry.changed(uri: uri, id: id, hash: hash) else { continue }
                do {
                    try await notify(uri)
                } catch {
                    Log.warn("Resource update notify failed for \(uri): \(error)", subsystem: "server")
                }
            } catch {
                Log.warn("Resource update diff failed for \(uri): \(error)", subsystem: "server")
            }
        }
        return true
    }
}
