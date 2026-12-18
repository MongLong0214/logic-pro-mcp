import Foundation
import Testing
@testable import LogicProMCP

@Suite("FlowWorklistTests")
struct FlowWorklistTests {
    static func repositoryFile(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(path)
    }

    static func committedRegistry() throws -> FlowRegistryDocument {
        try JSONDecoder().decode(
            FlowRegistryDocument.self, from: Data(contentsOf: repositoryFile("docs/ui-flows.json")))
    }

    static func rail() throws -> AXSnapshot.Document {
        try JSONDecoder().decode(
            AXSnapshot.Document.self,
            from: Data(contentsOf: repositoryFile("Tests/Fixtures/AX/logic-13.0-desktop-ko-track-headers.json")))
    }

    /// The same tree without the nodes `drop` names, at any depth.
    static func removing(
        from node: AXSnapshot.Node, where drop: (AXSnapshot.Node) -> Bool
    ) -> AXSnapshot.Node {
        AXSnapshot.Node(
            role: node.role, subrole: node.subrole, description: node.description, help: node.help,
            identifier: node.identifier, valueRange: node.valueRange,
            children: node.children.filter { !drop($0) }.map { removing(from: $0, where: drop) })
    }

    static func isMuteCheckbox(_ node: AXSnapshot.Node) -> Bool {
        guard node.role == "AXCheckBox", let description = node.description else { return false }
        return AXLocalePolicy.trackMuteButton.labels.contains { description.hasPrefix($0) }
    }

    @Test("every selector the registry names is one the atlas has")
    func registrySelectorsExist() throws {
        let registry = try Self.committedRegistry()
        let named = registry.flows.compactMapValues(\.atlasSelector)
        #expect(named["track.set_mute"] == SelectorID.trackHeaderMuteToggle.rawValue)
        #expect(named.count >= 8)
        for (flow, selector) in named {
            #expect(SelectorID(rawValue: selector) != nil, "\(flow) names unknown selector \(selector)")
        }
    }

    @Test("drift on a selector lists exactly the flows bound to it")
    func driftNamesItsFlows() throws {
        let registry = try JSONDecoder().decode(FlowRegistryDocument.self, from: Data("""
            {"flows": {
              "mixer.set_pan": {"atlas_selector": "trackHeaderPanControl"},
              "track.set_mute": {"atlas_selector": "trackHeaderMuteToggle"},
              "track.set_solo": {"atlas_selector": "trackHeaderSoloToggle"},
              "menu.file.save_as": {}
            }}
            """.utf8))
        func drifted(_ id: SelectorID, _ status: SelectorDriftStatus) -> SelectorDrift {
            SelectorDrift(
                selectorID: id, status: status, previousConfidence: 1, currentConfidence: 1,
                changedRoles: [], affectedOperations: [])
        }

        let items = FlowWorklist.remeasure(
            after: [
                drifted(.trackHeaderPanControl, .changed),
                drifted(.trackHeaderMuteToggle, .missing),
                drifted(.trackHeaderSoloToggle, .stable),
            ],
            in: registry)

        #expect(items == [
            FlowWorklistItem(flow: "mixer.set_pan", reasons: ["trackHeaderPanControl:changed"]),
            FlowWorklistItem(flow: "track.set_mute", reasons: ["trackHeaderMuteToggle:missing"]),
        ])
        #expect(FlowWorklist.unmeasured(
            uncovered: [.trackHeaderSoloToggle, .controlBar], in: registry) == ["track.set_solo"])
    }

    @Test("two versions of a track-header capture: the one that lost Mute puts only its flow on the list")
    func twoSnapshotVersions() throws {
        let registry = try Self.committedRegistry()
        let before = try Self.rail()
        #expect(AtlasDiff.candidates(in: before.root).contains { Self.isMuteCheckbox($0.node) },
                "the baseline has no Mute checkbox, so this case would measure nothing")

        let same = FlowWorklist.remeasure(
            after: AtlasDiff.between(baseline: before, current: before), in: registry)
        #expect(same.isEmpty, "an identical capture asked for re-measurement: \(same)")

        let after = AXSnapshot.Document(
            logicVersion: "13.1", locale: before.locale, scope: before.scope, capturedFrom: "synthetic",
            root: Self.removing(from: before.root, where: Self.isMuteCheckbox))
        let items = FlowWorklist.remeasure(
            after: AtlasDiff.between(baseline: before, current: after), in: registry)

        #expect(items.map(\.flow) == ["track.set_mute"], "worklist was \(items)")
        let item = try #require(items.first)
        #expect(item.reasons.allSatisfy { $0.hasPrefix("trackHeaderMuteToggle:") })

        // The rail never shows the control bar, so the transport flows are unmeasured, not stable.
        let unmeasured = FlowWorklist.unmeasured(
            uncovered: AtlasDiff.uncovered(baseline: before, current: after), in: registry)
        #expect(unmeasured.contains("transport.play"))
        #expect(!unmeasured.contains("track.set_solo"))
    }
}
