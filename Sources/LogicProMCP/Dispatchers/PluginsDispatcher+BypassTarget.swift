import Foundation
import MCP

extension PluginsDispatcher {
    /// The physical Mixer strip and insert slot `set_bypass_verified` acts on.
    struct BypassTarget {
        let physical: AXMixerStripBinding.Binding
        let reference: TargetReference
        let fingerprint: String?
        let slot: Int
    }

    enum BypassTargetOutcome {
        case success(BypassTarget)
        case failure(CallTool.Result)
    }

    /// #1906 live 12-20: `set_bypass_verified` took only a `mix_` reference, so the `trk_` ref
    /// logic://tracks issues and the `ins_` ref get_inventory issues were refused as stale. Each
    /// kind now names the strip:
    /// - `mix_`: the exact physical strip the Mixer census bound (unchanged).
    /// - `trk_`, or `ins_` (whose slot `slot` must be): the Arrange track, through every track
    ///   guard, then the live Mixer strip at the same position that carries the
    ///   track's name and is the only strip that does. When the Mixer's order differs from the
    ///   Arrange order there, the refusal says so and names the `mix_` reference to use instead.
    static func resolveBypassTarget(
        _ params: [String: Value], slot: Int, targetRegistry: TargetRegistry?, cache: StateCache,
        operation: String, axRuntime: AXLogicProElements.Runtime
    ) async -> BypassTargetOutcome {
        let raw = params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        var kind: TargetKind?
        if FeatureFlags.adr002TargetRef, let targetRegistry, let raw {
            kind = await targetRegistry.resolve(TargetReference(rawValue: raw))?.kind
        }
        switch kind {
        case .track?, .pluginInsert?:
            return await resolveArrangeBypassTarget(params, raw: raw, slot: slot, targetRegistry: targetRegistry,
                                                    cache: cache, operation: operation, axRuntime: axRuntime)
        default:
            // A mix_ reference, or one the resolver judges (unknown, stale, unavailable).
            switch await TargetRefResolver.resolveMutationIndex(
                params, targetRegistry: targetRegistry, cache: cache, operation: operation,
                invalidIndexResult: toolInvalidParamsResult("A physical Mixer target_ref is required"),
                acceptedKinds: [.mixerStrip]
            ) {
            case .failure(let result): return .failure(result)
            case .success(let resolved):
                guard let held = resolved.binding?.physicalMixerStrip, let reference = resolved.reference,
                      let descriptor = resolved.binding?.descriptor else {
                    return .failure(TargetRefResolver.staleTargetReferenceResult(raw, operation: operation))
                }
                // Logic rebuilds the Mixer's elements (an editor opening, a redraw); the strip is
                // re-found live here so nobody has to show the Mixer again for the reference to work.
                guard let physical = held.refreshed(index: descriptor.trackIndex, name: descriptor.trackName,
                                                    runtime: axRuntime) else {
                    return .failure(TargetRefResolver.staleTargetReferenceResult(raw, operation: operation))
                }
                return .success(.init(physical: physical, reference: reference,
                                      fingerprint: resolved.binding?.observedFingerprint, slot: slot))
            }
        }
    }

    private static func resolveArrangeBypassTarget(
        _ params: [String: Value], raw: String?, slot: Int, targetRegistry: TargetRegistry?,
        cache: StateCache, operation: String, axRuntime: AXLogicProElements.Runtime
    ) async -> BypassTargetOutcome {
        func stale(_ hint: String, _ extras: [String: Any] = [:]) -> BypassTargetOutcome {
            .failure(TargetRefResolver.staleTargetReferenceResult(raw, operation: operation, hint: hint, extras: extras))
        }
        let resolved: TargetRefResolver.Resolved
        switch await TargetRefResolver.resolveMutationIndex(
            params, targetRegistry: targetRegistry, cache: cache, operation: operation, indexKeys: ["track"],
            invalidIndexResult: toolInvalidParamsResult("target_ref required"), acceptedKinds: [.track, .pluginInsert]
        ) {
        case .failure(let result): return .failure(result)
        case .success(let value): resolved = value
        }
        guard let binding = resolved.binding, let reference = resolved.reference else {
            return .failure(TargetRefResolver.staleTargetReferenceResult(raw, operation: operation))
        }
        var expectedPlugin: String?
        if binding.kind == .pluginInsert {
            guard let insert = binding.pluginInsertIndex,
                  let identity = TargetRefResolver.pluginInsertIdentity(from: binding), !identity.isEmpty else {
                return stale("The insert reference does not name an occupied insert")
            }
            guard slot == insert else {
                return stale("slot \(slot) is not the slot of the insert reference (\(insert))")
            }
            expectedPlugin = identity
        }
        guard let projectPath = await cache.getProject().filePath, !projectPath.isEmpty else {
            return stale("The front project has no saved path, so its Mixer strip cannot be tied to the track reference")
        }
        let name = binding.descriptor.trackName
        let physical: AXMixerStripBinding.Binding
        switch AXMixerStripBinding.liveStrip(
            index: resolved.index, name: name, runtime: axRuntime,
            acceptingDocument: { AXMixerStripBinding.projectPath(ofDocument: $0)?.utf8.elementsEqual(projectPath.utf8) == true }
        ) {
        case .bound(let strip):
            physical = strip
        case .notAtIndex(let liveName, let sameNameCount, let stripCount):
            return stale("The Mixer strip at position \(resolved.index) is \(liveName.map { "'\($0)'" } ?? "absent"), not '\(name)' "
                + "(or '\(name)' names \(sameNameCount) strips): the Mixer's order differs from the Arrange order here, so a "
                + "track reference cannot name the strip. Pass that strip's mixer_strip_ref from logic://mixer.",
                ["mixer_position": resolved.index, "mixer_strip_name": liveName ?? NSNull(),
                 "strips_named_like_track": sameNameCount, "mixer_strip_count": stripCount])
        case .unread(let what):
            return stale("The live Mixer could not be read to find the strip of '\(name)' (\(what)). Show the Mixer, "
                + "or pass the strip's mixer_strip_ref from logic://mixer.", ["mixer_read_failure": what])
        }
        if let expectedPlugin {
            // The insert reference also names the plug-in it saw at that slot.
            let live = AXLogicProElements.pluginSlots(in: physical.strip, runtime: axRuntime.ax)?
                .first(where: { $0.index == slot })?.name
            guard let live, (VerifiedPluginCatalog.pluginID(forObservedName: live) ?? live) == expectedPlugin else {
                return stale("Insert slot \(slot) of '\(name)' no longer holds the plug-in the insert reference named",
                             ["expected_plugin": expectedPlugin, "observed_plugin": live ?? NSNull()])
            }
        }
        return .success(.init(physical: physical, reference: reference, fingerprint: binding.observedFingerprint, slot: slot))
    }
}
