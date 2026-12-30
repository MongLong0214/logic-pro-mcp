import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1906 live 12-20: get_param_verified, plan_parameter_changes and get_channel_eq_state_verified
/// answered stale_target_reference for a fresh trk_ ref from logic://tracks, because they accepted
/// only an insert's own ins_ ref. A track ref plus insert now names that insert through the same
/// inventory issuance; a ref that really went stale is still refused before any read.
private actor TrackRefInventoryChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private let inventory: String
    private(set) var operations: [(String, [String: String])] = []

    init(inventory: String) { self.inventory = inventory }

    func start() async throws {}
    func stop() async {}
    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        operations.append((operation, params))
        if operation == "plugin.get_inventory" { return .success(inventory) }
        return .success(HonestContract.encodeStateA(extras: ["operation": operation]))
    }
    func healthCheck() async -> ChannelHealth { .healthy(detail: "#1906 track-ref channel") }
    func recorded() -> [(String, [String: String])] { operations }
}

@Suite(.serialized)
struct Issue1906TrackRefPluginReadTests {
    private static let projectPath = "/tmp/Issue1906TrackRef.logicx"

    private static func inventory(trackName: String = "Studio Grand", path: String = projectPath) -> String {
        HonestContract.encodeV2StateA(extras: [
            "track": 3, "track_name": trackName, "mixer_strip_index": 3,
            "project_name": "Session", "project_file_path": path, "complete": true,
            "plugins": [
                ["insert": 0, "read_status": "ok", "occupied": true,
                 "name": "Channel EQ", "plugin_id": "logic.stock.effect.channel_eq"],
                ["insert": 1, "read_status": "ok", "occupied": true,
                 "name": "Compressor", "plugin_id": "logic.stock.effect.compressor"],
            ],
        ])
    }

    private func session() async -> (StateCache, TargetRegistry) {
        let cache = StateCache()
        await cache.updateProject(ProjectInfo(
            name: "Session",
            filePath: ProjectReferenceIssuance.canonicalObservedProjectPath(Self.projectPath)
        ))
        await cache.updateTracks([
            TrackState(id: 0, name: "Audio 1", type: .audio),
            TrackState(id: 1, name: "Audio 2", type: .audio),
            TrackState(id: 2, name: "Deluxe Classic", type: .softwareInstrument),
            TrackState(id: 3, name: "Studio Grand", type: .softwareInstrument),
        ])
        return (cache, TargetRegistry())
    }

    /// The trk_ ref exactly as the resource provider publishes it.
    private func trackRef(_ index: Int, cache: StateCache, registry: TargetRegistry) async throws -> String {
        let tracks = try await ResourceHandlers.read(
            uri: "logic://tracks", cache: cache, router: ChannelRouter(), targetRegistry: registry,
            fileReader: .unavailable
        )
        let rows = try #require(sharedJSONObject(sharedResourceText(tracks))?["data"] as? [[String: Any]])
        let ref = try #require(rows.first(where: { $0["id"] as? Int == index })?["track_ref"] as? String)
        #expect(ref.hasPrefix("trk_"))
        return ref
    }

    private func call(
        _ command: String, _ params: [String: Value], cache: StateCache, registry: TargetRegistry,
        inventory: String = inventory()
    ) async -> ([String: Any], [(String, [String: String])]) {
        let channel = TrackRefInventoryChannel(inventory: inventory)
        let router = ChannelRouter()
        await router.register(channel)
        let result = await PluginsDispatcher.handle(
            verifiedGate: VerifiedOpGate(), command: command, params: params,
            router: router, cache: cache, targetRegistry: registry
        )
        return (sharedJSONObject(sharedToolText(result)) ?? [:], await channel.recorded())
    }

    private static func request(_ command: String, ref: String) -> [String: Value] {
        switch command {
        case "get_channel_eq_state_verified":
            return ["target_ref": .string(ref), "insert": .int(0)]
        case "plan_parameter_changes":
            return ["target_ref": .string(ref), "insert": .int(1),
                    "changes": .array([.object(["param": .string("threshold"), "value": .int(38),
                                                "unit": .string("normalized")])])]
        default:
            return ["target_ref": .string(ref), "insert": .int(1), "param": .string("Knee")]
        }
    }

    @Test(arguments: ["get_param_verified", "plan_parameter_changes", "get_channel_eq_state_verified"])
    func trackRefFromResourceResolvesToTheReferencedInsert(_ command: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let (cache, registry) = await session()
            let ref = try await trackRef(3, cache: cache, registry: registry)

            let (object, operations) = await call(command, Self.request(command, ref: ref),
                                                  cache: cache, registry: registry)

            #expect(object["error"] as? String != "stale_target_reference")
            #expect(operations.first?.0 == "plugin.get_inventory")
            #expect(operations.first?.1["track"] == "3")
            let read = try #require(operations.dropFirst().first, "the referenced insert must be read")
            let eq = command == "get_channel_eq_state_verified"
            #expect(read.1["track"] == "3")
            #expect(read.1["expected_track_name"] == "Studio Grand")
            #expect(read.1["insert"] == (eq ? "0" : "1"))
            #expect(read.1["expected_plugin_identity"]
                == (eq ? "logic.stock.effect.channel_eq" : "logic.stock.effect.compressor"))
        }
    }

    @Test
    func trackRefReadEchoesTheInsertReferenceItResolvedTo() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let (cache, registry) = await session()
            let ref = try await trackRef(3, cache: cache, registry: registry)
            let (object, _) = await call("get_param_verified", Self.request("get_param_verified", ref: ref),
                                         cache: cache, registry: registry)
            #expect(object["state"] as? String == "A")
            let echoed = try #require(object["target_ref"] as? String)
            let binding = try #require(await registry.resolve(TargetReference(rawValue: echoed)))
            #expect(binding.kind == .pluginInsert)
            #expect(binding.pluginInsertIndex == 1)
            #expect(binding.descriptor == TargetDescriptor(trackIndex: 3, trackName: "Studio Grand"))
        }
    }

    @Test(arguments: ["topology", "project", "renamed"])
    func staleTrackRefIsStillRefusedBeforeAnyRead(_ drift: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let (cache, registry) = await session()
            let ref = try await trackRef(3, cache: cache, registry: registry)
            switch drift {
            case "topology": await registry.bumpTopologyGeneration()
            case "project": await registry.bumpProjectEpoch()
            default:
                await cache.updateTracks([
                    TrackState(id: 0, name: "Audio 1", type: .audio),
                    TrackState(id: 1, name: "Audio 2", type: .audio),
                    TrackState(id: 2, name: "Deluxe Classic", type: .softwareInstrument),
                    TrackState(id: 3, name: "Another Track", type: .softwareInstrument),
                ])
            }
            for command in ["get_param_verified", "plan_parameter_changes", "get_channel_eq_state_verified"] {
                let (object, operations) = await call(command, Self.request(command, ref: ref),
                                                      cache: cache, registry: registry)
                #expect(object["error"] as? String == "stale_target_reference", "\(command) \(drift)")
                let writeAttempted = try #require(object["write_attempted"] as? Bool)
                #expect(!writeAttempted)
                #expect(operations.isEmpty, "\(command) \(drift) must refuse before reading")
            }
        }
    }

    @Test(arguments: ["track", "document"])
    func trackRefWhoseInventoryObservesAnotherTargetIsRefusedWithoutARead(_ observed: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let (cache, registry) = await session()
            let ref = try await trackRef(3, cache: cache, registry: registry)
            let inventory = observed == "track"
                ? Self.inventory(trackName: "Another Track")
                : Self.inventory(path: "/tmp/Issue1906OtherDocument.logicx")
            let (object, operations) = await call(
                "get_param_verified", Self.request("get_param_verified", ref: ref),
                cache: cache, registry: registry, inventory: inventory
            )
            #expect(object["error"] as? String == "stale_target_reference")
            #expect(operations.map(\.0) == ["plugin.get_inventory"])
        }
    }

    @Test
    func inventoryAcceptsTrackReferenceWithoutInsert() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let (cache, registry) = await session()
            let ref = try await trackRef(3, cache: cache, registry: registry)
            let (body, operations) = await call("get_inventory", ["target_ref": .string(ref)],
                                                cache: cache, registry: registry)
            #expect(body["state"] as? String == "A")
            #expect(operations.first?.1["track"] == "3")
            #expect(operations.first?.1["expected_track_name"] == "Studio Grand")
        }
    }

    @Test
    func trackRefWithoutInsertAndUnboundMixerRefAreRefusedWithoutARead() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let (cache, registry) = await session()
            let ref = try await trackRef(3, cache: cache, registry: registry)
            let (missingInsert, noInsertOps) = await call(
                "get_param_verified", ["target_ref": .string(ref), "param": .string("Knee")],
                cache: cache, registry: registry
            )
            #expect(missingInsert["error"] as? String == "invalid_params")
            #expect(noInsertOps.isEmpty)

            let descriptor = TargetDescriptor(trackIndex: 3, trackName: "Studio Grand")
            let mixer = await registry.bind(kind: .mixerStrip, descriptor: descriptor,
                                            fingerprint: descriptor.fingerprint)
            let (mixerRefusal, mixerOps) = await call(
                "get_param_verified", Self.request("get_param_verified", ref: mixer.rawValue),
                cache: cache, registry: registry
            )
            #expect(mixerRefusal["error"] as? String == "stale_target_reference")
            let attempted = try #require(mixerRefusal["write_attempted"] as? Bool)
            #expect(!attempted)
            #expect(mixerOps.isEmpty)
        }
    }
}
