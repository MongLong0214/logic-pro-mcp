import CryptoKit
import Foundation
import MCP

/// #955: all parameters of one insert, a confirmed list of changes, and its undo. OSC only: no other surface
/// names every parameter and answers each write.
extension PluginsDispatcher {
    // Only the running server can attest to an analysis it issued. A second receipt
    // binds the exact insert at preview time, before the client asks for approval.
    private static let adviceKey = SymmetricKey(size: .bits256)

    static func issueAdvice(plugin: String, fingerprint: String, changes: Any, target: String = "") -> [String: String]? {
        guard let rows = changes as? [[String: Any]], !rows.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: [plugin, fingerprint, rows, target] as [Any], options: [.sortedKeys])
        else { return nil }
        let tag = HMAC<SHA256>.authenticationCode(for: data, using: adviceKey)
        var receipt = ["plugin": plugin, "artifact_fingerprint": fingerprint, "proof": Data(tag).base64EncodedString()]
        if !target.isEmpty { receipt["target_ref"] = target }
        return receipt
    }

    static let parameterBatchCommands: Set<String> = ["get_parameters_verified", "apply_parameters_verified", "undo_parameters_verified"]

    static func parameterBatch(command: String, params: [String: Value], router: ChannelRouter, cache: StateCache,
                               targetRegistry: TargetRegistry?) async -> CallTool.Result {
        var params = params
        let operation = "logic_plugins.\(command)"
        if let failure = await substituteTrackInsertReference(&params, operation: operation, router: router, cache: cache,
                                                              targetRegistry: targetRegistry) { return failure }
        let resolved: TargetRefResolver.Resolved
        switch await TargetRefResolver.resolveMutationIndex(
            params, targetRegistry: targetRegistry, cache: cache, operation: operation, indexKeys: [],
            invalidIndexResult: toolInvalidParamsResult("\(command) requires target_ref"), acceptedKinds: [.pluginInsert]
        ) {
        case .failure(let result): return result
        case .success(let value): resolved = value
        }
        guard let targetRegistry, let binding = resolved.binding, let project = await targetRegistry.currentProjectIdentity,
              let projectPath = project.projectFilePath,
              let plugin = TargetRefResolver.pluginInsertIdentity(from: binding), !plugin.isEmpty else {
            return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
        }
        if let advice = params["recommendation"]?.objectValue,
           advice["plugin"]?.stringValue != plugin || advice["target_ref"]?.stringValue != binding.reference.rawValue {
            return toolInvalidParamsResult("the recommendation belongs to another insert", extras: ["write_attempted": false])
        }
        var channelParams = ["track": String(resolved.index), "plugin": plugin, "mode": "duplicate_applyback",
                             "project_epoch": String(binding.projectEpoch),
                             "project_expected_path": projectPath, "expected_track_name": binding.descriptor.trackName]
        if params["recommendation"] != nil { channelParams["approved_insert"] = binding.reference.rawValue }
        if let failure = applyPluginInsertBinding(resolved, params: params, writeParams: &channelParams, operation: operation) { return failure }
        for (key, value) in [("changes", params["changes"]), ("compare_to", params["compare_to"]), ("recommendation", params["recommendation"])] {
            if let value { channelParams[key] = sortedJSON(ResourceHandlers.jsonObject(value)) }
        }
        if case .value(true) = strictBoolParam(params, "reset") {
            guard let start = OSCParameterTable.startState[plugin] else {
                return toolTextResult(HonestContract.encodeV2StateC(error: .invalidParams, extras: [
                    "operation": operation, "write_attempted": false,
                    "hint": "reset knows the state of a newly inserted \(OSCParameterTable.startState.keys.sorted().joined(separator: ", ")) only; for \(plugin) apply the parameters of an earlier get_parameters_verified",
                ]), isError: true)
            }
            // With changes as well, those take the place of the start values they name.
            let changes = (params["changes"]?.arrayValue ?? []).compactMap { ResourceHandlers.jsonObject($0) as? [String: Any] }
            let named = Set(changes.compactMap { $0["param"] as? String }.map {
                PluginParamIndexMap.normalized(OSCParameterTable.entry(plugin: plugin, param: $0)?.surfaceName ?? $0)
            })
            channelParams["changes"] = sortedJSON(start.filter { !named.contains(PluginParamIndexMap.normalized($0.name)) }
                .map { ["param": $0.name, "position": $0.position, "control": $0.control, "display": $0.display] } + changes)
        }
        if let key = params["idempotency_key"]?.stringValue { channelParams["idempotency_key"] = key }
        let result = await router.route(operation: "plugin.\(command)", params: channelParams)
        let answered = toolTextResult(result)
        guard await targetRegistry.resolve(binding.reference) != nil, await targetRegistry.currentProjectIdentity == project else {
            // What was written stays reported; only the reference is no longer good for the next call.
            return answered
        }
        return TargetRefResolver.addEvidence(resolved.reference, fingerprint: binding.observedFingerprint, to: answered)
    }

    /// Nil when the request can go on; otherwise the refusal, made before the gate and before anything is read.
    static func parameterBatchRefusal(command: String, params: [String: Value]) -> CallTool.Result? {
        func refuse(_ hint: String) -> CallTool.Result { toolInvalidParamsResult(hint, extras: ["write_attempted": false]) }
        func rows(_ key: String) -> Bool {
            guard let rows = params[key]?.arrayValue, !rows.isEmpty else { return false }
            return rows.allSatisfy { $0.objectValue != nil }
        }
        let text: (String) -> Bool = { !(params[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        guard text("target_ref") else { return refuse("\(command) requires target_ref (an insert's ins_, or a track's trk_ with insert)") }
        if params["insert"] != nil, (intParamOrNil(params, "insert") ?? -1) < 0 { return refuse("insert must be an Int >= 0") }
        if command == "get_parameters_verified" {
            return params["compare_to"] == nil || rows("compare_to") ? nil : refuse("compare_to must be the parameters list of an earlier get_parameters_verified")
        }
        guard text("idempotency_key") else { return refuse("\(command) requires idempotency_key") }
        guard command == "apply_parameters_verified" else { return nil }
        let reset: Bool
        switch strictBoolParam(params, "reset") {
        case .value(let value): reset = value
        case .missing: reset = false
        case .invalid(let hint): return refuse("reset \(hint)")
        }
        guard params["changes"] == nil || rows("changes") else { return refuse("changes must be a non-empty array of {param, value, unit}") }
        guard params["changes"] != nil || reset else { return refuse("give changes, reset:true, or both") }
        if let recommendation = params["recommendation"] {
            guard let fingerprint = recommendation.objectValue?["artifact_fingerprint"]?.stringValue,
                  !fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return refuse("recommendation requires a non-empty artifact_fingerprint")
            }
            guard !reset, let changes = params["changes"], let target = params["target_ref"]?.stringValue,
                  target.hasPrefix("ins_"), let plugin = recommendation.objectValue?["plugin"]?.stringValue,
                  let approved = issueAdvice(plugin: plugin, fingerprint: fingerprint,
                                             changes: ResourceHandlers.jsonObject(changes), target: target) else {
                return refuse("recommendation requires the issued changes and exact insert")
            }
            let supplied = recommendation.objectValue?.compactMapValues { $0.stringValue }
            guard supplied?.count == recommendation.objectValue?.count else { return refuse("invalid recommendation") }
            if case .value(true) = strictBoolParam(params, "confirmed") {
                guard supplied == approved else { return refuse("recommendation does not match the approved insert and settings") }
            } else {
                guard supplied == issueAdvice(plugin: plugin, fingerprint: fingerprint, changes: ResourceHandlers.jsonObject(changes))
                else { return refuse("the recording or recommended settings did not match issued advice") }
                let required = DestructivePolicy.terminalConfirmationResponse(command: command, level: "L2")
                return toolTextResult(OSCChannel.merging(["recommendation": approved], into: required), isError: true)
            }
        }
        switch strictBoolParam(params, "confirmed") {
        case .value(true): return nil
        case .invalid(let hint): return refuse("confirmed \(hint)")
        case .missing, .value(false):
            return toolTextResult(DestructivePolicy.terminalConfirmationResponse(command: command, level: "L2"), isError: true)
        }
    }

    private static func sortedJSON(_ object: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
}
