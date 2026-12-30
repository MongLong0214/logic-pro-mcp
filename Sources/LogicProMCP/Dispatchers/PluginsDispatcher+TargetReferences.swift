import Foundation
import MCP

extension PluginsDispatcher {
    /// No synthetic Arrange track or insert reference for a physical strip.
    /// Keep both the registered element and its issued name through AX readback.
    static func routeMixerPlugin(
        command: String, params: [String: Value], channelParams: [String: String],
        router: ChannelRouter, cache: StateCache, registry: TargetRegistry?,
        runtime: AXLogicProElements.Runtime
    ) async -> CallTool.Result {
        let operation = "logic_plugins.\(command)"
        let raw = params["target_ref"]?.stringValue
        let resolved: TargetRefResolver.Resolved
        switch await TargetRefResolver.resolveMutationIndex(
            params, targetRegistry: registry, cache: cache, operation: operation,
            invalidIndexResult: toolInvalidParamsResult("Mixer target_ref required"), acceptedKinds: [.mixerStrip]
        ) {
        case .failure(let result): return result
        case .success(let value): resolved = value
        }
        guard let binding = resolved.binding, let held = binding.physicalMixerStrip,
              let path = held.projectPath else {
            return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation,
                hint: "Use a fresh mix_ reference from logic://mixer or a trk_ reference for an Arrange track")
        }
        if command != "get_inventory" {
            guard let insert = intParamOrNil(params, "insert"), insert >= 0,
                  params["unit"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) != MCUChannel.pluginUnit else {
                return toolInvalidParamsResult("A mix_ reference needs insert >= 0 and an AX parameter unit")
            }
        }
        return await AXMixerStripBinding.$current.withValue(held) {
            guard let target = AXPluginTrackBinding.resolvePluginTarget(
                track: resolved.index, mixer: held.mixer, runtime: runtime
            ), target.trackName.utf8.elementsEqual(binding.descriptor.trackName.utf8) else {
                return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation)
            }
            var request = channelParams
            request["mixer_strip_index"] = String(resolved.index)
            request["expected_track_name"] = target.trackName
            if command == "get_param_verified" || command == "get_channel_eq_state_verified" {
                guard let insert = intParamOrNil(params, keys: ["insert"]),
                      let slots = AccessibilityChannel.verifiedInsertSlots(in: held.strip, runtime: runtime.ax),
                      slots.indices.contains(insert), slots[insert].readStatus == .occupiedReadable,
                      let name = slots[insert].name,
                      let plugin = VerifiedPluginCatalog.pluginID(forObservedName: name),
                      command != "get_channel_eq_state_verified" || plugin == "logic.stock.effect.channel_eq",
                      ["plugin", "plugin_id", "plugin_name"].allSatisfy({ key in
                          guard let alias = params[key]?.stringValue else { return true }
                          return VerifiedPluginCatalog.canonicalPluginID(from: alias) == plugin
                      }) else {
                    return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation)
                }
                request["plugin"] = plugin
                request["insert"] = String(insert)
                request["expected_plugin_identity"] = plugin
                request["expected_slot_read_status"] = "ok"
                request["project_expected_path"] = path
                request["param"] = params["param"]?.stringValue
                request["unit"] = params["unit"]?.stringValue
            }
            if let expected = params["project_expected_path"]?.stringValue,
               !AppleScriptChannel.projectPathsMatch(expected, path) {
                return toolTextResult(.error(HonestContract.encodeV2StateC(error: .projectIdentityMismatch,
                    extras: ["operation": operation, "write_attempted": false])))
            }
            guard await registry?.resolve(binding.reference) != nil else {
                return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation)
            }
            let result = await routedTextResult(router, operation: "plugin.\(command)", params: request)
            if command.hasPrefix("get_"), await registry?.resolve(binding.reference) == nil {
                return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation)
            }
            return TargetRefResolver.addEvidence(resolved.reference, fingerprint: binding.observedFingerprint, to: result)
        }
    }

    static func addInventoryTargetReferences(
        to result: CallTool.Result,
        cache: StateCache,
        targetRegistry: TargetRegistry?,
        targetSnapshot: TargetRegistrySnapshot? = nil
    ) async -> CallTool.Result {
        guard FeatureFlags.adr002TargetRef,
              let targetRegistry,
              case .text(let rawJSON, let annotations, let meta) = result.content.first,
              var object = decodedJSONObject(rawJSON),
              object["state"] as? String == "A",
              object["complete"] as? Bool == true,
              let track = object["track"] as? Int,
              track >= 0,
              let trackName = object["track_name"] as? String,
              !trackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              // The track's association was observed: its Mixer strip, or the number the control
              // surface reported while it named the track.
              (object["mixer_strip_index"] as? Int).map({ $0 >= 0 }) == true
                || (object["surface_track_number"] as? Int) == track + 1,
              let projectName = object["project_name"] as? String,
              !projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let projectFilePath = object["project_file_path"] as? String,
              !projectFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              var plugins = object["plugins"] as? [[String: Any]] else {
            return result
        }

        var snapshot: TargetRegistrySnapshot
        if let targetSnapshot {
            snapshot = targetSnapshot
        } else {
            snapshot = await targetRegistry.currentSnapshot
        }
        guard let canonicalProjectPath = ProjectReferenceIssuance.canonicalObservedProjectPath(
            projectFilePath
        ) else { return result }
        let observedProject = ProjectInfo(name: projectName, filePath: canonicalProjectPath)
        guard let observedSnapshot = await targetRegistry.snapshotForObservedProject(
            observedProject,
            ifCurrent: snapshot,
            stoppingWhen: { false }
        ) else {
            return result
        }
        snapshot = observedSnapshot
        switch await ProjectReferenceIssuance.issue(
            cached: observedProject,
            registry: targetRegistry,
            snapshot: snapshot
        ) {
        case .issued(let reference):
            object["project_ref"] = reference.rawValue
        case .unobserved, .stale:
            return result
        }
        let tracks = await cache.getTracks()
        // Inventory's independently observed Arrange identity owns the binding.
        // The cache may corroborate it, but cannot manufacture a name or turn a
        // Mixer ordinal into an Arrange index.
        // MCU feedback can create index-shaped rows whose generated names are not
        // an Arrange observation. They cannot contradict the inventory's native
        // track-name read; only a live-identity-backed cache row can corroborate
        // or invalidate that identity.
        let cachedTracks = tracks.filter { $0.id == track && $0.liveIdentityBacked }
        guard cachedTracks.count <= 1,
              cachedTracks.allSatisfy({ $0.name.utf8.elementsEqual(trackName.utf8) }) else { return result }
        let descriptor = TargetDescriptor(trackIndex: track, trackName: trackName)
        var changed = false
        for index in plugins.indices {
            guard let insert = plugins[index]["insert"] as? Int, insert >= 0,
                  plugins.filter({ $0["insert"] as? Int == insert }).count == 1 else {
                continue
            }
            let pluginIdentity: String
            switch plugins[index]["read_status"] as? String {
            case "ok":
                guard plugins[index]["occupied"] as? Bool == true,
                      let name = plugins[index]["name"] as? String,
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let observedID = VerifiedPluginCatalog.pluginID(forObservedName: name)
                if let reportedID = plugins[index]["plugin_id"] as? String {
                    guard !reportedID.isEmpty, reportedID == observedID else { continue }
                    pluginIdentity = reportedID
                } else {
                    pluginIdentity = observedID ?? name
                }
            case "empty":
                guard plugins[index]["occupied"] as? Bool == false,
                      !(plugins[index]["name"] is String),
                      !(plugins[index]["plugin_id"] is String) else { continue }
                pluginIdentity = ""
            default:
                continue
            }
            let fingerprint = TargetRefResolver.pluginInsertFingerprint(
                descriptor: descriptor,
                insert: insert,
                pluginIdentity: pluginIdentity
            )
            guard let reference = await targetRegistry.bind(
                kind: .pluginInsert,
                descriptor: descriptor,
                fingerprint: fingerprint,
                snapshot: snapshot
            ) else {
                continue
            }
            plugins[index]["plugin_insert_ref"] = reference.rawValue
            changed = true
        }
        guard changed else { return result }
        object["plugins"] = plugins
        let echoed = ResourceHandlers.encodeJSONObject(object)
        guard echoed != rawJSON else { return result }

        var content = result.content
        content[0] = .text(text: echoed, annotations: annotations, _meta: meta)
        return CallTool.Result(
            content: content,
            structuredContent: structuredContentValue(fromToolText: echoed),
            isError: result.isError,
            _meta: result._meta
        )
    }

    /// A `trk_` track_ref (as logic://tracks issues it) plus `insert` names the same insert as
    /// that insert's own `plugin_insert_ref`. Resolve the track reference with every track guard,
    /// read that track's inventory, issue the insert reference exactly as get_inventory does, and
    /// hand the request on with it, so the insert-reference path and all its guards run unchanged.
    /// Insert references, unknown and stale references are left for that path to judge.
    static func substituteTrackInsertReference(
        _ params: inout [String: Value],
        operation: String,
        router: ChannelRouter,
        cache: StateCache,
        targetRegistry: TargetRegistry?
    ) async -> CallTool.Result? {
        guard FeatureFlags.adr002TargetRef, let targetRegistry,
              let raw = params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let binding = await targetRegistry.resolve(TargetReference(rawValue: raw)) else { return nil }
        switch binding.kind {
        case .track:
            break
        case .mixerStrip:
            // Only the remaining Arrange-only commands reach this branch.
            return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation,
                hint: "target_ref is a mix_ Mixer strip reference; this command takes the trk_ track_ref "
                    + "with insert, or the insert's plugin_insert_ref from get_inventory")
        case .project, .pluginInsert:
            return nil
        }
        guard let insert = intParamOrNil(params, keys: ["insert"]), insert >= 0 else {
            return toolInvalidParamsResult("A trk_ target_ref needs insert (Int >= 0); or pass the insert's plugin_insert_ref from get_inventory")
        }
        let track: TargetRefResolver.Resolved
        switch await TargetRefResolver.resolveMutationIndex(
            params, targetRegistry: targetRegistry, cache: cache, operation: operation,
            indexKeys: ["track"], invalidIndexResult: toolInvalidParamsResult("target_ref required"),
            acceptedKinds: [.track]
        ) {
        case .failure(let result): return result
        case .success(let resolved): track = resolved
        }
        // logic://tracks issues track refs without a project identity. Bind it from the same cache,
        // as logic://project does, so the inventory's native project read corroborates that
        // document instead of treating it as newly observed and retiring the track ref.
        _ = await ProjectReferenceIssuance.issue(
            cached: await cache.getProject(), registry: targetRegistry,
            snapshot: await targetRegistry.currentSnapshot
        )
        let snapshot = await targetRegistry.currentSnapshot
        let inventory = await addInventoryTargetReferences(
            to: await routedTextResult(router, operation: "plugin.get_inventory",
                                       params: ["track": String(track.index)]),
            cache: cache, targetRegistry: targetRegistry, targetSnapshot: snapshot
        )
        var object: [String: Any] = [:]
        if case .text(let text, _, _) = inventory.content.first { object = decodedJSONObject(text) ?? [:] }
        let plugins = object["plugins"] as? [[String: Any]] ?? []
        guard let insertRef = plugins.first(where: { $0["insert"] as? Int == insert })?["plugin_insert_ref"] as? String,
              let insertBinding = await targetRegistry.resolve(TargetReference(rawValue: insertRef)),
              insertBinding.kind == .pluginInsert,
              insertBinding.descriptor == binding.descriptor else {
            var extras: [String: Any] = [:]
            if let error = object["error"] as? String { extras["inventory_error"] = error }
            return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation,
                hint: "No complete inventory of the referenced track issued a reference for insert \(insert)",
                extras: extras)
        }
        // The inventory can observe a different document; the track ref must survive that read.
        guard await targetRegistry.resolve(binding.reference) != nil else {
            return TargetRefResolver.staleTargetReferenceResult(raw, operation: operation)
        }
        params["target_ref"] = .string(insertRef)
        return nil
    }

    static func applyPluginInsertBinding(
        _ resolved: TargetRefResolver.Resolved,
        params: [String: Value],
        writeParams: inout [String: String],
        operation: String
    ) -> CallTool.Result? {
        guard let binding = resolved.binding, binding.kind == .pluginInsert else {
            return nil
        }
        guard let insert = binding.pluginInsertIndex,
              let pluginIdentity = TargetRefResolver.pluginInsertIdentity(from: binding) else {
            return TargetRefResolver.staleTargetReferenceResult(
                params["target_ref"]?.stringValue,
                operation: operation
            )
        }
        for key in ["insert", "slot"] where params[key] != nil {
            guard let requestedInsert = intParamOrNil(params, keys: [key]),
                  requestedInsert >= 0,
                  requestedInsert == insert else {
                return TargetRefResolver.staleTargetReferenceResult(
                    params["target_ref"]?.stringValue,
                    operation: operation
                )
            }
        }
        let inserting = operation == "logic_plugins.insert_verified"
        guard inserting ? pluginIdentity.isEmpty : !pluginIdentity.isEmpty else {
            return TargetRefResolver.staleTargetReferenceResult(
                params["target_ref"]?.stringValue, operation: operation
            )
        }
        if !inserting {
            let requestedIdentity: String?
            if operation == "logic_plugins.set_eq_band_verified" {
                requestedIdentity = "logic.stock.effect.channel_eq"
            } else {
                requestedIdentity = writeParams["plugin"]
            }
            guard let requestedIdentity,
                  (VerifiedPluginCatalog.canonicalPluginID(from: requestedIdentity) ?? requestedIdentity)
                    == (VerifiedPluginCatalog.canonicalPluginID(from: pluginIdentity) ?? pluginIdentity) else {
                return TargetRefResolver.staleTargetReferenceResult(
                    params["target_ref"]?.stringValue, operation: operation
                )
            }
        }
        writeParams["insert"] = String(insert)
        writeParams["expected_slot_read_status"] = pluginIdentity.isEmpty ? "empty" : "ok"
        writeParams["expected_plugin_identity"] = pluginIdentity
        return nil
    }
}
