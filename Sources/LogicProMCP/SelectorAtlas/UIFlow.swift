import Foundation

enum UIFlow {
    enum Rung: String, Decodable, Sendable {
        case press = "AXPress"
        case keyboard
    }

    struct Plan: Decodable, Equatable, Sendable {
        let channels: [String: [String]]
        let ladders: [String: [Rung]]
    }

    struct Registry: Decodable {
        let server: Plan
        let logic: [String: String]
    }

    // The executable may be distributed by itself. Accept a registry only when
    // its complete routing section agrees with this binary, never arbitrary routes.
    static let plan: Plan? = {
        let decoder = JSONDecoder()
        guard let shipped = try? decoder.decode(Plan.self, from: Data(embedded.utf8)) else { return nil }
        var url = Bundle.main.url(forResource: "ui-flows", withExtension: "json")
        #if DEBUG
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/ui-flows.json")
        if url == nil && FileManager.default.fileExists(atPath: source.path) { url = source }
        #endif
        guard let url else { return shipped }
        guard let bytes = try? Data(contentsOf: url),
              let registry = try? decoder.decode(Registry.self, from: bytes),
              registry.logic["measured_host"] == "Logic Pro \(AXLocalePolicy.currentLogicVersion) (\(AXLocalePolicy.currentLogicBuild))",
              registry.server == shipped else { return nil }
        return registry.server
    }()

    static let channels: [String: [ChannelID]] = {
        guard let plan else { return [:] }
        var routes: [String: [ChannelID]] = [:]
        for (name, paths) in plan.channels {
            let ids = paths.compactMap(ChannelID.init(rawValue:))
            guard ids.count == paths.count else { return [:] }
            routes[name] = ids
        }
        return routes
    }()

    static func rungs(_ key: String) -> [Rung] { plan?.ladders[key] ?? [] }

    struct Button: Sendable {
        let operation: OperationID
        let name: String
        let labels: AXLocalePolicy.LabelSet
        let reportAs: String
        /// nil means invert the observed value. Play and Record request an absolute state.
        let desired: Bool?

        init(_ operation: OperationID, _ name: String, _ labels: AXLocalePolicy.LabelSet,
             _ desired: Bool?, reportCanonical: Bool = false) {
            self.operation = operation
            self.name = name
            self.labels = labels
            self.desired = desired
            reportAs = reportCanonical ? labels.canonical : name
        }
    }

    // The receipt's control name is an API contract (#255).
    static let buttons = [
        Button(.transportToggleCycle, AXLocalePolicy.cycleRangeLabel.canonical, AXLocalePolicy.transportCycleControl, nil),
        Button(.transportToggleMetronome, "Metronome", AXLocalePolicy.transportMetronomeControl, nil),
        Button(.transportToggleCountIn, "CountIn", AXLocalePolicy.transportCountInControl, nil, reportCanonical: true),
        Button(.transportToggleAutopunch, "AutoPunch", AXLocalePolicy.transportAutopunchControl, nil, reportCanonical: true),
        Button(.transportPlay, "Play", AXLocalePolicy.transportPlayControl, true),
        Button(.transportRecord, AXLocalePolicy.transportRecordControl.canonical, AXLocalePolicy.transportRecordControl, true),
    ]

    static func controlBarControl(_ name: String) -> Button? {
        let matches = buttons.filter { $0.name == name }
        return matches.count == 1 ? matches[0] : nil
    }
}
