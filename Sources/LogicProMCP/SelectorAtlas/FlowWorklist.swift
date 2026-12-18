import Foundation

/// The part of `docs/ui-flows.json` the product reads to turn selector drift into a list of flows
/// to measure again. The registry's full shape is `docs/ui-flows.schema.json`.
struct FlowRegistryDocument: Decodable, Sendable {
    struct Flow: Decodable, Sendable {
        /// The `SelectorID` this flow's control is found by, when an adopted selector covers it.
        let atlasSelector: String?

        enum CodingKeys: String, CodingKey {
            case atlasSelector = "atlas_selector"
        }
    }

    let flows: [String: Flow]
}

struct FlowWorklistItem: Codable, Equatable, Sendable {
    let flow: String
    let reasons: [String]
}

enum FlowWorklist {
    /// Flows to measure again after `AtlasDiff.between` compared two Logic versions: every flow
    /// bound to a selector whose drift is anything but `.stable`.
    static func remeasure(
        after drifts: [SelectorDrift],
        in registry: FlowRegistryDocument
    ) -> [FlowWorklistItem] {
        var reasons: [String: Set<String>] = [:]
        for drift in drifts where drift.status != .stable {
            for (flow, entry) in registry.flows where entry.atlasSelector == drift.selectorID.rawValue {
                reasons[flow, default: []].insert("\(drift.selectorID.rawValue):\(drift.status.rawValue)")
            }
        }
        return reasons.sorted { $0.key < $1.key }
            .map { FlowWorklistItem(flow: $0.key, reasons: $0.value.sorted()) }
    }

    /// Flows whose selector no capture pair measured (`AtlasDiff.uncovered`). They are not stable:
    /// nothing looked at them.
    static func unmeasured(
        uncovered: Set<SelectorID>,
        in registry: FlowRegistryDocument
    ) -> [String] {
        let names = Set(uncovered.map(\.rawValue))
        return registry.flows
            .filter { $0.value.atlasSelector.map(names.contains) == true }
            .map(\.key)
            .sorted()
    }
}
