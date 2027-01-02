@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

private actor ADR002ATestChannel: Channel {
    nonisolated let id: ChannelID
    private let inventoryResponse: String?
    private(set) var executedOperations: [(String, [String: String])] = []

    init(id: ChannelID, inventoryResponse: String? = nil) {
        self.id = id
        self.inventoryResponse = inventoryResponse
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executedOperations.append((operation, params))
        if operation == "plugin.get_inventory", let inventoryResponse {
            return .success(inventoryResponse)
        }
        return .success(HonestContract.encodeStateA(extras: ["operation": operation]))
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "ADR-002-a synthetic channel")
    }

    func operations() -> [(String, [String: String])] {
        executedOperations
    }
}

@Suite(.serialized)
struct ADR002ATargetKindTests {
    /// PRD-007: the LIVE header scan corresponding to `cacheWithTracks`. The
    /// seed-set ops corroborate against the live surface, never the cache, so
    /// index-path tests must supply both.
    private let liveTrackHeaders: @Sendable () -> [Int: String]? = {
        [0: "Kick", 1: "Snare", 2: "Bass"]
    }

    private func cacheWithTracks() async -> StateCache {
        let cache = StateCache()
        await cache.updateTracks([
            TrackState(id: 0, name: "Kick", type: .audio),
            TrackState(id: 1, name: "Snare", type: .audio),
            TrackState(id: 2, name: "Bass", type: .audio),
        ])
        return cache
    }

    private func router(
        inventoryResponse: String? = nil,
        ids: [ChannelID] = [.accessibility]
    ) async -> (ChannelRouter, [ADR002ATestChannel]) {
        let router = ChannelRouter()
        let channels = ids.map { ADR002ATestChannel(id: $0, inventoryResponse: inventoryResponse) }
        for channel in channels {
            await router.register(channel)
        }
        return (router, channels)
    }

    private func customPluginFingerprint(
        index: Int = 2,
        name: String = "Bass",
        insert: Int,
        plugin: String?
    ) -> String {
        let descriptor = TargetDescriptor(trackIndex: index, trackName: name)
        return "\(descriptor.fingerprint)|insert=\(insert)|plugin=\(plugin ?? "")"
    }

    private func object(_ result: CallTool.Result) -> [String: Any] {
        sharedJSONObject(sharedToolText(result)) ?? [:]
    }

    @Test
    func testMixerResourceEmitsStableFirstClassMixerStripRef() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let fixture = try Issue291PhysicalStripReferenceTests.Fixture(aux: true)
            let tracksBeforeProject = await cache.getTracks()
            await cache.updateProject(ProjectInfo(name: "Session", filePath: fixture.bundle.path))
            await cache.updateTracks(tracksBeforeProject)
            let nameField = fixture.b.makeAXRuntime().children(fixture.strips[2])[0]
            fixture.b.setAttribute(nameField, kAXValueAttribute as String, "Bass")
            let physicalRows = try #require(AccessibilityChannel.defaultGetMixerStates(runtime: fixture.logic, stoppingWhen: { false }).states)
            await cache.updateChannelStrips([physicalRows[2]])
            let registry = TargetRegistry()
            let router = ChannelRouter()

            let first = try await ResourceHandlers.read(
                uri: "logic://mixer",
                cache: cache,
                router: router,
                targetRegistry: registry
            )
            let second = try await ResourceHandlers.read(
                uri: "logic://mixer",
                cache: cache,
                router: router,
                targetRegistry: registry
            )
            let firstStrip = try #require(
                (sharedJSONObject(sharedResourceText(first))?["strips"] as? [[String: Any]])?.first
            )
            let secondStrip = try #require(
                (sharedJSONObject(sharedResourceText(second))?["strips"] as? [[String: Any]])?.first
            )
            let reference = try #require(firstStrip["mixer_strip_ref"] as? String)
            #expect(reference == secondStrip["mixer_strip_ref"] as? String)
            #expect(reference.hasPrefix("mix_"))

            let tracks = try await ResourceHandlers.read(
                uri: "logic://tracks",
                cache: cache,
                router: router,
                targetRegistry: registry
            )
            let trackReference = try #require(
                (sharedJSONObject(sharedResourceText(tracks))?["data"] as? [[String: Any]])?.first?["track_ref"] as? String
            )
            #expect(trackReference.hasPrefix("trk_"))
            #expect(reference != trackReference)

            let binding = await registry.resolve(TargetReference(rawValue: reference))
            #expect(binding?.kind == .mixerStrip)
            #expect(binding?.observedFingerprint == TargetDescriptor(trackIndex: 2, trackName: "Bass").fingerprint)

            let individualFirst = try await ResourceHandlers.read(
                uri: "logic://mixer/2",
                cache: cache,
                router: router,
                targetRegistry: registry
            )
            let individualSecond = try await ResourceHandlers.read(
                uri: "logic://mixer/2",
                cache: cache,
                router: router,
                targetRegistry: registry
            )
            let individualFirstStrip = try #require(
                sharedJSONObject(sharedResourceText(individualFirst))?["strip"] as? [String: Any]
            )
            let individualSecondStrip = try #require(
                sharedJSONObject(sharedResourceText(individualSecond))?["strip"] as? [String: Any]
            )
            #expect(individualFirstStrip["mixer_strip_ref"] as? String == reference)
            #expect(individualFirstStrip["mixer_strip_ref"] as? String == individualSecondStrip["mixer_strip_ref"] as? String)
        }
    }

    @Test
    func testPluginInventoryEmitsStableFirstClassInsertRefs() async throws {
        let inventory = HonestContract.encodeV2StateA(extras: [
            "operation": "logic_plugins.get_inventory",
            "track": 2,
            "track_name": "Bass",
            "mixer_strip_index": 4,
            "project_name": "Session",
            "project_file_path": "/tmp/Session.logicx",
            "complete": true,
            "plugins": [
                [
                    "insert": 0,
                    "read_status": "ok",
                    "occupied": true,
                    "name": "Gain",
                    "plugin_id": "logic.stock.effect.gain",
                    "bypassed": false,
                ],
                [
                    "insert": 1,
                    "read_status": "empty",
                    "occupied": false,
                    "name": NSNull(),
                    "plugin_id": NSNull(),
                    "bypassed": NSNull(),
                ],
            ],
        ])
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let (router, channels) = await router(inventoryResponse: inventory)
            let registry = TargetRegistry()

            let first = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "get_inventory",
                params: ["track": .int(2)],
                router: router,
                cache: cache,
                targetRegistry: registry
            )
            let second = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "get_inventory",
                params: ["track": .int(2)],
                router: router,
                cache: cache,
                targetRegistry: registry
            )
            let firstPlugins = try #require(object(first)["plugins"] as? [[String: Any]])
            let secondPlugins = try #require(object(second)["plugins"] as? [[String: Any]])
            #expect(firstPlugins.count == 2)
            for index in firstPlugins.indices {
                let reference = try #require(firstPlugins[index]["plugin_insert_ref"] as? String)
                #expect(reference.hasPrefix("ins_"))
                #expect(reference == secondPlugins[index]["plugin_insert_ref"] as? String)
            }
            let binding = await registry.resolve(
                TargetReference(rawValue: firstPlugins[0]["plugin_insert_ref"] as! String)
            )
            #expect(binding?.kind == .pluginInsert)
            let v1 = try #require(binding?.observedFingerprint.contains("insert=0"))
            #expect(v1)
            let v2 = try #require(binding?.observedFingerprint.contains("logic.stock.effect.gain"))
            #expect(v2)
            #expect((await channels[0].operations()).count == 2)
        }
    }

    @Test
    func testPluginInventoryRequiresObservedAssociationAndCompleteReadableChain() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let registry = TargetRegistry()
            let base: [String: Any] = [
                "track": 2, "track_name": "Bass", "mixer_strip_index": 4, "complete": true,
                "project_name": "Session", "project_file_path": "/tmp/Session.logicx",
                "plugins": [["insert": 0, "read_status": "ok", "occupied": true,
                             "name": "Gain", "plugin_id": "logic.stock.effect.gain"]],
            ]
            for (key, value) in [
                ("track_name", NSNull()), ("track_name", "" as Any),
                ("track_name", "Hi Synth" as Any), ("mixer_strip_index", NSNull()),
                ("mixer_strip_index", -1 as Any), ("complete", false as Any),
                ("project_name", NSNull()), ("project_file_path", NSNull()),
            ] {
                var extras = base
                extras[key] = value
                let result = await PluginsDispatcher.addInventoryTargetReferences(
                    to: toolTextResult(HonestContract.encodeV2StateA(extras: extras)),
                    cache: cache, targetRegistry: registry
                )
                let plugins = try #require(object(result)["plugins"] as? [[String: Any]])
                #expect(plugins[0]["plugin_insert_ref"] == nil)
                #expect(plugins[0]["name"] as? String == "Gain")
            }
            // No cached row is needed to name a track that was actually read;
            // conversely the missing observed name above must never become Track N.
            let uncached = await PluginsDispatcher.addInventoryTargetReferences(
                to: toolTextResult(HonestContract.encodeV2StateA(extras: base)),
                cache: StateCache(), targetRegistry: registry
            )
            let plugins = try #require(object(uncached)["plugins"] as? [[String: Any]])
            let raw = try #require(plugins[0]["plugin_insert_ref"] as? String)
            let binding = await registry.resolve(TargetReference(rawValue: raw))
            #expect(binding?.descriptor.trackName == "Bass")

            let exactCache = StateCache()
            await exactCache.updateTracks([TrackState(id: 2, name: "Caf\u{00e9}", type: .audio)])
            var byteDistinct = base
            byteDistinct["track_name"] = "Cafe\u{0301}"
            let refused = await PluginsDispatcher.addInventoryTargetReferences(
                to: toolTextResult(HonestContract.encodeV2StateA(extras: byteDistinct)),
                cache: exactCache,
                targetRegistry: TargetRegistry()
            )
            let refusedPlugins = try #require(object(refused)["plugins"] as? [[String: Any]])
            #expect(refusedPlugins[0]["plugin_insert_ref"] == nil)
        }
    }

    @Test
    func testInventoryInsertRefResolvesBeforeTrackCachePopulation() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = StateCache()
            await cache.updateTracks([
                TrackState(
                    id: 13,
                    name: "Track 14",
                    type: .unknown,
                    liveIdentityBacked: false
                ),
            ])
            let registry = TargetRegistry()
            let inventory = await PluginsDispatcher.addInventoryTargetReferences(
                to: toolTextResult(HonestContract.encodeV2StateA(extras: [
                    "track": 13,
                    "track_name": "Audio 13",
                    "mixer_strip_index": 12,
                    "project_name": "Session",
                    "project_file_path": "/tmp/Session.logicx",
                    "complete": true,
                    "plugins": [[
                        "insert": 1,
                        "read_status": "ok",
                        "occupied": true,
                        "name": "Compressor",
                        "plugin_id": "logic.stock.effect.compressor",
                    ]],
                ])),
                cache: cache,
                targetRegistry: registry
            )
            let plugins = try #require(object(inventory)["plugins"] as? [[String: Any]])
            let reference = try #require(plugins[0]["plugin_insert_ref"] as? String)

            let resolved = await TargetRefResolver.resolveMutationIndex(
                ["target_ref": .string(reference)],
                targetRegistry: registry,
                cache: cache,
                operation: "logic_plugins.get_param_verified",
                indexKeys: ["track"],
                invalidIndexResult: toolInvalidParamsResult("target_ref required"),
                acceptedKinds: [.pluginInsert]
            )

            // #2080: one character copied wrong is a reference that was never given out, not an expired one.
            guard case .failure(let refused) = await TargetRefResolver.resolveMutationIndex(
                ["target_ref": .string(String(reference.dropLast()) + (reference.last == "A" ? "B" : "A"))],
                targetRegistry: registry, cache: cache, operation: "logic_plugins.get_param_verified",
                invalidIndexResult: toolInvalidParamsResult("target_ref required"), acceptedKinds: [.pluginInsert]
            ) else {
                Issue.record("a reference that was never given out must be refused")
                return
            }
            #expect(try object(refused)["error"] as? String == "stale_target_reference")
            #expect(try object(refused)["hint"] as? String == TargetRefResolver.unknownReferenceHint)
            let old = TargetDescriptor(trackIndex: 1, trackName: "Old"), other = TargetRegistry()
            let expired = await other.bind(kind: .track, descriptor: old, fingerprint: old.fingerprint)
            await other.bumpProjectEpoch()
            #expect(await other.resolve(expired) == nil)
            #expect(await other.hasIssued(expired))

            guard case .success(let target) = resolved else {
                Issue.record("fresh inventory plugin_insert_ref must resolve without waiting for the poller")
                return
            }
            #expect(target.index == 13)
            #expect(target.binding?.descriptor.trackName == "Audio 13")

            let (readRouter, channels) = await router()
            let read = await PluginsDispatcher.handle(
                verifiedGate: VerifiedOpGate(),
                command: "get_param_verified",
                params: [
                    "target_ref": .string(reference),
                    "param": .string("threshold"),
                ],
                router: readRouter,
                cache: cache,
                targetRegistry: registry
            )
            let readIsError = try #require(read.isError)
            #expect(!readIsError)
            #expect((await channels[0].operations()).first?.1["track"] == "13")
            #expect((await channels[0].operations()).first?.1["expected_track_name"] == "Audio 13")
            #expect((await channels[0].operations()).first?.1["project_expected_path"]
                == ProjectReferenceIssuance.canonicalObservedProjectPath("/tmp/Session.logicx"))

            await cache.updateTracks([
                TrackState(id: 13, name: "Different Track", type: .audio),
            ])
            let contradicted = await TargetRefResolver.resolveMutationIndex(
                ["target_ref": .string(reference)],
                targetRegistry: registry,
                cache: cache,
                operation: "logic_plugins.get_param_verified",
                indexKeys: ["track"],
                invalidIndexResult: toolInvalidParamsResult("target_ref required"),
                acceptedKinds: [.pluginInsert]
            )
            guard case .failure(let refusal) = contradicted else {
                Issue.record("a populated contradictory cache row must invalidate the reference")
                return
            }
            #expect(object(refusal)["error"] as? String == "stale_target_reference")
        }
    }

    @Test
    func testInventoryProjectObservationInvalidatesPriorDocumentReferences() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("lpm-project-alias-\(UUID().uuidString)", isDirectory: true)
            let realProject = root.appendingPathComponent("New Session.logicx", isDirectory: true)
            let aliasProject = root.appendingPathComponent("Alias.logicx", isDirectory: true)
            try FileManager.default.createDirectory(at: realProject, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                atPath: aliasProject.path,
                withDestinationPath: realProject.path
            )
            defer { try? FileManager.default.removeItem(at: root) }

            let registry = TargetRegistry()
            let oldSnapshot = await registry.currentSnapshot
            let oldProjectDescriptor = try #require(ProjectReferenceIssuance.descriptor(
                name: "Old Session",
                filePath: "/tmp/Old Session.logicx",
                epoch: oldSnapshot.projectEpoch
            ))
            let oldProject = try #require(await registry.bind(
                kind: .project,
                descriptor: oldProjectDescriptor,
                fingerprint: oldProjectDescriptor.fingerprint,
                snapshot: oldSnapshot
            ))
            let oldTrack = TargetDescriptor(trackIndex: 13, trackName: "Audio 13")
            let oldInsert = try #require(await registry.bind(
                kind: .pluginInsert,
                descriptor: oldTrack,
                fingerprint: TargetRefResolver.pluginInsertFingerprint(
                    descriptor: oldTrack,
                    insert: 1,
                    pluginIdentity: "logic.stock.effect.compressor"
                ),
                snapshot: oldSnapshot
            ))

            let inventory = await PluginsDispatcher.addInventoryTargetReferences(
                to: toolTextResult(HonestContract.encodeV2StateA(extras: [
                    "track": 13,
                    "track_name": "Audio 13",
                    "mixer_strip_index": 12,
                    "project_name": "New Session",
                    "project_file_path": aliasProject.path,
                    "complete": true,
                    "plugins": [[
                        "insert": 1,
                        "read_status": "ok",
                        "occupied": true,
                        "name": "Compressor",
                        "plugin_id": "logic.stock.effect.compressor",
                    ]],
                ])),
                cache: StateCache(),
                targetRegistry: registry
            )

            let body = object(inventory)
            let newProject = try #require(body["project_ref"] as? String)
            let plugins = try #require(body["plugins"] as? [[String: Any]])
            let newInsert = try #require(plugins[0]["plugin_insert_ref"] as? String)
            #expect(await registry.resolve(oldProject) == nil)
            #expect(await registry.resolve(oldInsert) == nil)

            let current = await registry.currentSnapshot
            let sameProject = ProjectInfo(
                name: "New Session",
                filePath: realProject.resolvingSymlinksInPath().standardizedFileURL.path
            )
            let renewed = await registry.snapshotForObservedProject(
                sameProject,
                ifCurrent: current,
                stoppingWhen: { false }
            )
            #expect(renewed == current)
            #expect(await registry.resolve(TargetReference(rawValue: newProject)) != nil)
            #expect(await registry.resolve(TargetReference(rawValue: newInsert)) != nil)
        }
    }

    @Test
    func testPluginInventoryNeverReferencesUnreadableOrContradictorySlots() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cases: [[[String: Any]]] = [
                [["insert": 0, "read_status": "unreadable", "occupied": true, "name": "Gain"]],
                [["insert": 0, "read_status": "ok", "occupied": true]],
                [["insert": 0, "read_status": "ok", "occupied": false, "name": "Gain"]],
                [["insert": 0, "read_status": "ok", "occupied": true, "name": "Gain",
                  "plugin_id": "logic.stock.effect.compressor"]],
                [["insert": 0, "read_status": "empty", "occupied": false, "name": "Gain"]],
                [["insert": 0, "read_status": "empty", "occupied": true]],
                [["insert": 0, "read_status": "empty", "occupied": false],
                 ["insert": 0, "read_status": "empty", "occupied": false]],
            ]
            for slots in cases {
                let result = await PluginsDispatcher.addInventoryTargetReferences(
                    to: toolTextResult(HonestContract.encodeV2StateA(extras: [
                        "track": 2, "track_name": "Bass", "mixer_strip_index": 4,
                        "complete": true, "plugins": slots,
                    ])), cache: await cacheWithTracks(), targetRegistry: TargetRegistry()
                )
                let returned = try #require(object(result)["plugins"] as? [[String: Any]])
                #expect(returned.count == slots.count)
                #expect(returned.allSatisfy { $0["plugin_insert_ref"] == nil })
            }
        }
    }

    @Test
    func testBassInsertRefUsesArrangeNineNotMixerElevenAndRejectsSelectorConflicts() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = StateCache()
            await cache.updateTracks([
                TrackState(id: 9, name: "Bass", type: .audio),
                TrackState(id: 11, name: "Hi Synth", type: .softwareInstrument),
            ])
            let registry = TargetRegistry()
            let inventory = await PluginsDispatcher.addInventoryTargetReferences(
                to: toolTextResult(HonestContract.encodeV2StateA(extras: [
                    "track": 9, "track_name": "Bass", "mixer_strip_index": 11,
                    "project_name": "Project", "project_file_path": "/tmp/project.logicx",
                    "complete": true,
                    "plugins": [["insert": 5, "read_status": "ok", "occupied": true,
                                 "name": "Compressor", "plugin_id": "logic.stock.effect.compressor"]],
                ])), cache: cache, targetRegistry: registry
            )
            let plugins = try #require(object(inventory)["plugins"] as? [[String: Any]])
            let reference = try #require(plugins[0]["plugin_insert_ref"] as? String)
            let binding = await registry.resolve(TargetReference(rawValue: reference))
            #expect(binding?.descriptor == TargetDescriptor(trackIndex: 9, trackName: "Bass"))
            let params: [String: Value] = [
                "target_ref": .string(reference), "track": .int(9), "insert": .int(5),
                "plugin": .string("Compressor"), "param": .string("threshold"), "value": .double(38),
                "unit": .string("normalized"), "mode": .string("duplicate_applyback"),
                "project_expected_path": .string("/tmp/project.logicx"),
            ]
            let (router, channels) = await router()
            let success = await PluginsDispatcher.handle(
                verifiedGate: VerifiedOpGate(), command: "set_param_verified", params: params,
                router: router, cache: cache, targetRegistry: registry
            )
            let successWasNotAnError = success.isError != true
            #expect(successWasNotAnError)
            #expect((await channels[0].operations()).first?.1["track"] == "9")
            #expect((await channels[0].operations()).first?.1["expected_track_name"] == "Bass")
            for (key, value) in [("track", 11), ("insert", 6), ("slot", 6)] {
                var conflicting = params
                conflicting[key] = .int(value)
                let (blockedRouter, blockedChannels) = await self.router()
                let refused = await PluginsDispatcher.handle(
                    verifiedGate: VerifiedOpGate(), command: "set_param_verified", params: conflicting,
                    router: blockedRouter, cache: cache, targetRegistry: registry
                )
                #expect(object(refused)["error"] as? String == "stale_target_reference")
                let writeAttempted = try #require(object(refused)["write_attempted"] as? Bool)
                #expect(!writeAttempted)
                #expect((await blockedChannels[0].operations()).isEmpty)
            }
        }
    }

    @Test
    func testPluginInsertRefRetainsOriginalPluginIdentityAndEmptyState() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let registry = TargetRegistry()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let occupied = await registry.bind(kind: .pluginInsert, descriptor: descriptor,
                fingerprint: customPluginFingerprint(insert: 0, plugin: "logic.stock.effect.compressor"))
            let empty = await registry.bind(kind: .pluginInsert, descriptor: descriptor,
                fingerprint: customPluginFingerprint(insert: 1, plugin: nil))
            for (command, reference, requestedPlugin) in [
                ("set_param_verified", occupied, "Gain"),
                ("set_eq_band_verified", occupied, "Channel EQ"),
                ("set_param_verified", empty, "Compressor"),
                ("set_eq_band_verified", empty, "Channel EQ"),
                ("insert_verified", occupied, "Gain"),
            ] {
                let (router, channels) = await router()
                let result = await PluginsDispatcher.handle(
                    verifiedGate: VerifiedOpGate(), command: command,
                    params: [
                        "target_ref": .string(reference.rawValue), "plugin": .string(requestedPlugin),
                        "param": .string("threshold"), "band": .string("Peak 1"),
                        "parameter": .string("Frequency"), "value": .double(38),
                        "unit": .string("normalized"), "mode": .string("duplicate_applyback"),
                        "project_expected_path": .string("/tmp/project.logicx"),
                    ], router: router, cache: cache, targetRegistry: registry
                )
                #expect(object(result)["error"] as? String == "stale_target_reference")
                let writeAttempted = try #require(object(result)["write_attempted"] as? Bool)
                #expect(!writeAttempted)
                #expect((await channels[0].operations()).isEmpty)
            }
        }
    }

    @Test(arguments: ["project_epoch", "topology"])
    func testPluginInventorySkipsRefsWhenSnapshotTurnsStaleBeforeBind(_ drift: String) async throws {
        let inventory = HonestContract.encodeV2StateA(extras: [
            "operation": "logic_plugins.get_inventory",
            "track": 2,
            "track_name": "Bass",
            "mixer_strip_index": 4,
            "project_name": "Project",
            "project_file_path": "/tmp/project.logicx",
            "complete": true,
            "plugins": [[
                "insert": 0,
                "read_status": "ok",
                "occupied": true,
                "name": "Gain",
                "plugin_id": "logic.stock.effect.gain",
            ]],
        ])
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let registry = TargetRegistry()
            let snapshot = await registry.currentSnapshot
            if drift == "project_epoch" {
                await registry.bumpProjectEpoch()
            } else {
                await registry.bumpTopologyGeneration()
            }

            let result = await PluginsDispatcher.addInventoryTargetReferences(
                to: toolTextResult(inventory),
                cache: cache,
                targetRegistry: registry,
                targetSnapshot: snapshot
            )
            let plugins = try #require(object(result)["plugins"] as? [[String: Any]])
            #expect(plugins[0]["plugin_insert_ref"] == nil)
        }
    }

    @Test
    func testMixerStripAndPluginInsertRefsResolveAndEchoFingerprintEvidence() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let fixture = try Issue291PhysicalStripReferenceTests.Fixture(aux: true)
            let tracksBeforeProject = await cache.getTracks()
            await cache.updateProject(ProjectInfo(name: "Session", filePath: fixture.bundle.path))
            await cache.updateTracks(tracksBeforeProject)
            let nameField = fixture.b.makeAXRuntime().children(fixture.strips[2])[0]
            fixture.b.setAttribute(nameField, kAXValueAttribute as String, "Bass")
            let physicalRows = try #require(AccessibilityChannel.defaultGetMixerStates(runtime: fixture.logic, stoppingWhen: { false }).states)
            await cache.updateChannelStrips([physicalRows[2]])
            let registry = TargetRegistry()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let mixerReference = await registry.bind(
                kind: .mixerStrip,
                descriptor: descriptor,
                fingerprint: descriptor.fingerprint,
                physicalMixerStrip: physicalRows[2].physicalBinding
            )
            let pluginFingerprint = customPluginFingerprint(insert: 0, plugin: "logic.stock.effect.gain")
            let pluginReference = await registry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: pluginFingerprint
            )
            let emptyInsertFingerprint = customPluginFingerprint(insert: 1, plugin: nil)
            let emptyInsertReference = await registry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: emptyInsertFingerprint
            )
            let (mixerRouter, mixerChannels) = await router()

            let volume = await MixerDispatcher.handle(
                command: "set_volume",
                params: ["target_ref": .string(mixerReference.rawValue), "level_db": .string("-20.0")],
                router: mixerRouter,
                cache: cache,
                targetRegistry: registry,
                verifiedGate: VerifiedOpGate()
            )
            let volumeBody = object(volume)
            let v1 = try #require(volume.isError)
            #expect(!v1)
            #expect(volumeBody["target_ref"] as? String == mixerReference.rawValue)
            #expect(volumeBody["target_fingerprint"] as? String == descriptor.fingerprint)
            let mixerOperationsAfterVolume = await mixerChannels[0].operations()
            #expect(mixerOperationsAfterVolume.first?.1 == ["index": "2", "level_db": "-20.0"])

            let pan = await MixerDispatcher.handle(
                command: "set_pan",
                params: ["target_ref": .string(mixerReference.rawValue), "value": .double(-0.25)],
                router: mixerRouter,
                cache: cache,
                targetRegistry: registry,
                verifiedGate: VerifiedOpGate()
            )
            let v2 = try #require(pan.isError)
            #expect(!v2)
            #expect(object(pan)["target_fingerprint"] as? String == descriptor.fingerprint)

            let pluginParams: [String: Value] = [
                "target_ref": .string(pluginReference.rawValue),
                "plugin": .string("logic.stock.effect.gain"),
                "param": .string("gain_db"),
                "value": .double(0.5),
                "unit": .string("db"),
                "mode": .string("duplicate_applyback"),
                "project_expected_path": .string("/tmp/project.logicx"),
            ]
            let (pluginRouter, pluginChannels) = await router()
            let setParam = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "set_param_verified",
                params: pluginParams,
                router: pluginRouter,
                cache: cache,
                targetRegistry: registry
            )
            let setParamBody = object(setParam)
            let v3 = try #require(setParam.isError)
            #expect(!v3)
            #expect(setParamBody["target_ref"] as? String == pluginReference.rawValue)
            #expect(setParamBody["target_fingerprint"] as? String == pluginFingerprint)
            let pluginOperationsAfterSetParam = await pluginChannels[0].operations()
            #expect(pluginOperationsAfterSetParam.first?.1["track"] == "2")
            #expect(pluginOperationsAfterSetParam.first?.1["insert"] == "0")
            #expect(pluginOperationsAfterSetParam.first?.1["expected_plugin_identity"] == "logic.stock.effect.gain")
            #expect(pluginOperationsAfterSetParam.first?.1["expected_slot_read_status"] == "ok")

            let (insertRouter, insertChannels) = await router()
            let insert = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "insert_verified",
                params: [
                    "target_ref": .string(emptyInsertReference.rawValue),
                    "plugin": .string("Gain"),
                    "mode": .string("duplicate_applyback"),
                    "project_expected_path": .string("/tmp/project.logicx"),
                ],
                router: insertRouter,
                cache: cache,
                targetRegistry: registry
            )
            let v4 = try #require(insert.isError)
            #expect(!v4)
            #expect(object(insert)["target_fingerprint"] as? String == emptyInsertFingerprint)
            let insertOperations = await insertChannels[0].operations()
            #expect(insertOperations.first?.1["track"] == "2")
            #expect(insertOperations.first?.1["insert"] == "1")
            #expect(insertOperations.first?.1["expected_plugin_identity"] == "")
            #expect(insertOperations.first?.1["expected_slot_read_status"] == "empty")
        }
    }

    @Test
    func testPluginInsertRefTrackNameDelimiterCannotChangeInsertIndex() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let trackName = "ベース|insert=7|plugin=偽物"
            let cache = StateCache()
            await cache.updateTracks([
                TrackState(id: 2, name: trackName, type: .audio),
            ])
            let registry = TargetRegistry()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: trackName)
            let fingerprint = customPluginFingerprint(
                index: 2,
                name: trackName,
                insert: 0,
                plugin: "logic.stock.effect.gain"
            )
            let reference = await registry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: fingerprint
            )
            let (router, channels) = await router()

            let result = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "set_param_verified",
                params: [
                    "target_ref": .string(reference.rawValue),
                    "plugin": .string("Gain"),
                    "param": .string("gain_db"),
                    "value": .double(0.5),
                    "unit": .string("db"),
                    "mode": .string("duplicate_applyback"),
                    "project_expected_path": .string("/tmp/project.logicx"),
                ],
                router: router,
                cache: cache,
                targetRegistry: registry
            )

            let v1 = try #require(result.isError)
            #expect(!v1)
            #expect((await channels[0].operations()).first?.1["insert"] == "0")
            #expect((await channels[0].operations()).first?.1["expected_plugin_identity"] == "logic.stock.effect.gain")
        }
    }

    @Test
    func testMalformedPluginInsertFingerprintReturnsNilWithoutTrap() {
        for fingerprint in [
            "0:-1:x|insert=0|plugin=G",
            "0:9223372036854775807:x|insert=0|plugin=G",
        ] {
            #expect(TargetDescriptor.pluginInsertIndex(from: fingerprint) == nil)
        }
    }

    @Test
    func testWrongKindReferencesFailClosedBeforeMixerPluginOrTrackWrite() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let registry = TargetRegistry()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let mixerReference = await registry.bind(
                kind: .mixerStrip,
                descriptor: descriptor,
                fingerprint: descriptor.fingerprint
            )
            let pluginReference = await registry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: customPluginFingerprint(insert: 1, plugin: "logic.stock.effect.gain")
            )
            let (router, channels) = await router()

            let mixerResult = await MixerDispatcher.handle(
                command: "set_volume",
                params: ["target_ref": .string(pluginReference.rawValue), "level_db": .string("-20.0")],
                router: router,
                cache: cache,
                targetRegistry: registry,
                verifiedGate: VerifiedOpGate()
            )
            let v1 = try #require(mixerResult.isError)
            #expect(v1)
            #expect(object(mixerResult)["error"] as? String == "stale_target_reference")

            let pluginResult = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "set_param_verified",
                params: [
                    "target_ref": .string(mixerReference.rawValue),
                    "plugin": .string("logic.stock.effect.gain"),
                    "param": .string("gain_db"),
                    "value": .double(0.5),
                    "unit": .string("db"),
                    "mode": .string("duplicate_applyback"),
                    "project_expected_path": .string("/tmp/project.logicx"),
                ],
                router: router,
                cache: cache,
                targetRegistry: registry
            )
            let v2 = try #require(pluginResult.isError)
            #expect(v2)
            #expect(object(pluginResult)["error"] as? String == "stale_target_reference")

            let insertResult = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "insert_verified",
                params: [
                    "target_ref": .string(mixerReference.rawValue),
                    "plugin": .string("Gain"),
                    "mode": .string("duplicate_applyback"),
                    "project_expected_path": .string("/tmp/project.logicx"),
                ],
                router: router,
                cache: cache,
                targetRegistry: registry
            )
            let v3 = try #require(insertResult.isError)
            #expect(v3)
            #expect(object(insertResult)["error"] as? String == "stale_target_reference")

            let trackResult = await TrackDispatcher.handle(
                command: "select",
                params: ["target_ref": .string(mixerReference.rawValue)],
                router: router,
                cache: cache,
                targetRegistry: registry
            )
            let v4 = try #require(trackResult.isError)
            #expect(v4)
            #expect(object(trackResult)["error"] as? String == "stale_target_reference")
            #expect((await channels[0].operations()).isEmpty)
        }
    }

    @Test
    func testNewKindReferenceAfterTopologyBumpFailsClosedWithoutWrite() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = await cacheWithTracks()
            let registry = TargetRegistry()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let reference = await registry.bind(
                kind: .mixerStrip,
                descriptor: descriptor,
                fingerprint: descriptor.fingerprint
            )
            let before = await cache.getTracks().map { "\($0.id)|\($0.name)|\($0.levelDB ?? "")" }
            await registry.bumpTopologyGeneration()
            let (staleMixerRouter, channels) = await router()
            let result = await MixerDispatcher.handle(
                command: "set_volume",
                params: ["target_ref": .string(reference.rawValue), "level_db": .string("-20.0")],
                router: staleMixerRouter,
                cache: cache,
                targetRegistry: registry,
                verifiedGate: VerifiedOpGate()
            )
            let v1 = try #require(result.isError)
            #expect(v1)
            #expect(object(result)["error"] as? String == "stale_target_reference")
            #expect((await channels[0].operations()).isEmpty)
            #expect(await cache.getTracks().map { "\($0.id)|\($0.name)|\($0.levelDB ?? "")" } == before)

            let pluginRegistry = TargetRegistry()
            let pluginReference = await pluginRegistry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: customPluginFingerprint(insert: 1, plugin: "logic.stock.effect.gain")
            )
            await pluginRegistry.bumpTopologyGeneration()
            let (pluginRouter, pluginChannels) = await router()
            let insert = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "insert_verified",
                params: [
                    "target_ref": .string(pluginReference.rawValue),
                    "plugin": .string("Gain"),
                    "mode": .string("duplicate_applyback"),
                    "project_expected_path": .string("/tmp/project.logicx"),
                ],
                router: pluginRouter,
                cache: cache,
                targetRegistry: pluginRegistry
            )
            let v2 = try #require(insert.isError)
            #expect(v2)
            #expect(object(insert)["error"] as? String == "stale_target_reference")
            #expect((await pluginChannels[0].operations()).isEmpty)
        }
    }

    @Test
    func testFlagOffNewTargetRefSupplyFailsClosedWithoutWrite() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let cache = await cacheWithTracks()
            let registry = TargetRegistry()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let reference = await registry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: customPluginFingerprint(insert: 1, plugin: "logic.stock.effect.gain")
            )
            let (router, channels) = await router()
            let result = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "insert_verified",
                params: [
                    "target_ref": .string(reference.rawValue),
                    "plugin": .string("Gain"),
                    "mode": .string("duplicate_applyback"),
                    "project_expected_path": .string("/tmp/project.logicx"),
                ],
                router: router,
                cache: cache,
                targetRegistry: registry
            )
            let v1 = try #require(result.isError)
            #expect(v1)
            #expect(object(result)["error"] as? String == "target_ref_unavailable")
            #expect((await channels[0].operations()).isEmpty)
        }
    }

    @Test
    func testTrackDuplicateBumpsTopologyExactlyOnce() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let registry = TargetRegistry()
            let cache = await cacheWithTracks()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let reference = await registry.bind(
                kind: .track,
                descriptor: descriptor,
                fingerprint: descriptor.fingerprint
            )
            let (duplicateRouter, _) = await router(ids: [.accessibility, .cgEvent])
            let result = await TrackDispatcher.handle(
                command: "duplicate",
                params: ["index": .int(2), "expected_name": .string("Bass")],
                router: duplicateRouter,
                cache: cache,
                targetRegistry: registry,
                liveTrackNames: liveTrackHeaders
            )
            let v1 = try #require(result.isError)
            #expect(!v1)
            #expect(await registry.currentTopologyGeneration == 1)

            let (staleRouter, staleChannels) = await router()
            let stale = await TrackDispatcher.handle(
                command: "select",
                params: ["target_ref": .string(reference.rawValue)],
                router: staleRouter,
                cache: cache,
                targetRegistry: registry
            )
            let v2 = try #require(stale.isError)
            #expect(v2)
            #expect(object(stale)["error"] as? String == "stale_target_reference")
            #expect((await staleChannels[0].operations()).isEmpty)
        }
    }

    @Test
    func testTrackSetInstrumentBumpsTopologyExactlyOnceAfterStateA() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let registry = TargetRegistry()
            let cache = await cacheWithTracks()
            let (router, _) = await router()
            let result = await TrackDispatcher.handle(
                command: "set_instrument",
                params: [
                    "index": .int(2),
                    "path": .string("/tmp/instrument.patch"),
                    "expected_name": .string("Bass"),
                ],
                router: router,
                cache: cache,
                targetRegistry: registry,
                liveTrackNames: liveTrackHeaders
            )
            let v1 = try #require(result.isError)
            #expect(!v1)
            #expect(await registry.currentTopologyGeneration == 1)
        }
    }

    @Test
    func testStateASetInstrumentInvalidatesPriorMixerStripReference() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let registry = TargetRegistry()
            let cache = await cacheWithTracks()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let reference = await registry.bind(
                kind: .mixerStrip,
                descriptor: descriptor,
                fingerprint: descriptor.fingerprint
            )
            let (mutationRouter, _) = await router()
            let mutation = await TrackDispatcher.handle(
                command: "set_instrument",
                params: [
                    "index": .int(2),
                    "path": .string("/tmp/instrument.patch"),
                    "expected_name": .string("Bass"),
                ],
                router: mutationRouter,
                cache: cache,
                targetRegistry: registry,
                liveTrackNames: liveTrackHeaders
            )
            let v1 = try #require(mutation.isError)
            #expect(!v1)
            #expect(await registry.currentTopologyGeneration == 1)

            let (staleRouter, staleChannels) = await router()
            let stale = await MixerDispatcher.handle(
                command: "set_volume",
                params: ["target_ref": .string(reference.rawValue), "level_db": .string("-20.0")],
                router: staleRouter,
                cache: cache,
                targetRegistry: registry,
                verifiedGate: VerifiedOpGate()
            )
            let v2 = try #require(stale.isError)
            #expect(v2)
            #expect(object(stale)["error"] as? String == "stale_target_reference")
            #expect((await staleChannels[0].operations()).isEmpty)
        }
    }

    @Test
    func testLegacyPluginInsertBumpsTopologyExactlyOnceAfterStateA() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let registry = TargetRegistry()
            let cache = await cacheWithTracks()
            let (router, _) = await router()
            let result = await MixerDispatcher.handle(
                command: "insert_plugin",
                params: [
                    "track": .int(2),
                    "slot": .int(1),
                    "plugin_name": .string("Gain"),
                    "confirmed": .bool(true),
                ],
                router: router,
                cache: cache,
                targetRegistry: registry,
                verifiedGate: VerifiedOpGate()
            )
            let v1 = try #require(result.isError)
            #expect(!v1)
            #expect(await registry.currentTopologyGeneration == 1)
        }
    }

    @Test
    func testStateALegacyPluginInsertInvalidatesPriorPluginInsertReference() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let registry = TargetRegistry()
            let cache = await cacheWithTracks()
            let descriptor = TargetDescriptor(trackIndex: 2, trackName: "Bass")
            let reference = await registry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: customPluginFingerprint(insert: 1, plugin: "logic.stock.effect.gain")
            )
            let (mutationRouter, _) = await router()
            let mutation = await MixerDispatcher.handle(
                command: "insert_plugin",
                params: [
                    "track": .int(2),
                    "slot": .int(1),
                    "plugin_name": .string("Gain"),
                    "confirmed": .bool(true),
                ],
                router: mutationRouter,
                cache: cache,
                targetRegistry: registry,
                verifiedGate: VerifiedOpGate()
            )
            let v1 = try #require(mutation.isError)
            #expect(!v1)
            #expect(await registry.currentTopologyGeneration == 1)

            let (staleRouter, staleChannels) = await router()
            let stale = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(),
                command: "insert_verified",
                params: [
                    "target_ref": .string(reference.rawValue),
                    "plugin": .string("Gain"),
                    "mode": .string("duplicate_applyback"),
                    "project_expected_path": .string("/tmp/project.logicx"),
                ],
                router: staleRouter,
                cache: cache,
                targetRegistry: registry
            )
            let v2 = try #require(stale.isError)
            #expect(v2)
            #expect(object(stale)["error"] as? String == "stale_target_reference")
            #expect((await staleChannels[0].operations()).isEmpty)
        }
    }
}
