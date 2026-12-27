@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// Trimmed from the two 2026-12-12 navigation censuses for each locale.
// Keep the toolbar, File > Export siblings, sheet buttons and one strip's controls.
struct LocaleReplayTests {
    @Test(arguments: AXLocalePolicy.topLevelMenuTitlesByLocale.map { $0.locale })
    func readers(_ locale: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let external = ProcessInfo.processInfo.environment["LOCALE_DUMPS"]
        let directory = external
            .map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("Fixtures/Locale")
        typealias Node = [String: Any]
        let data = try Data(contentsOf: directory.appendingPathComponent(locale + ".json"))
        let dump = try #require(try JSONSerialization.jsonObject(with: data) as? Node)
        #expect(dump["lang"] as? String == locale)
        if external != nil {
            let host = try #require(dump["logic"] as? Node)
            let env = ProcessInfo.processInfo.environment
            let version = try #require(env["LOCALE_LOGIC_VERSION"])
            let build = try #require(env["LOCALE_LOGIC_BUILD"])
            #expect(LogicProSupport.usesLogic13Behavior(version))
            #expect(!build.isEmpty)
            #expect(host["app"] as? String == "Logic Pro")
            #expect(host["version"] as? String == version)
            #expect(host["build"] as? String == build)
        } else {
            for surface in ["arrange-menus", "arrange-track_creation-navigated"] {
                let record = root.appendingPathComponent("docs/observations/2026-12-12-\(locale)-\(surface)-census.json")
                let source = try JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? Node
                // ef95cc51d: this replay belongs to the retained census, even after a release bump.
                let host = try #require(source?["host"] as? Node)
                #expect(host["app"] as? String == "Logic Pro")
                #expect(host["locale"] as? String == locale)
                #expect(host["version"] as? String == "13.0")
                #expect(host["build"] as? String == "7801")
            }
        }
        let fake = FakeAXRuntimeBuilder()
        let app = fake.element(1)
        var next = 1
        func replay(_ node: Node) throws -> AXUIElement {
            next += 1
            let element = fake.element(next)
            for (key, value) in node where key != "c" && key != "w" && !(value is NSNull) {
                fake.setAttribute(element, "AX" + key, value)
            }
            if let width = node["w"] as? Double {
                fake.setAttribute(element, "AXSize", axSize(width, 0))
            }
            let children = try #require(node["c"] as? [Node])
            fake.setChildren(element, try children.map(replay))
            return element
        }
        let window = try replay(#require(dump["window"] as? Node))
        let menus = try replay(#require(dump["menus"] as? Node))
        fake.setAttribute(app, "AXMenuBar", menus)
        fake.setAttribute(app, "AXWindows", [window])
        fake.setAttribute(app, "AXMainWindow", window)
        let runtime = fake.makeLogicRuntime(appElement: app)
        #expect(AXLogicProElements.logicUILocaleIdentifier(runtime: runtime) == locale)
        let path = [AXLocalePolicy.fileMenuBar, AXLocalePolicy.exportMenuItem,
                    AXLocalePolicy.allMIDITracksAsMIDIFileMenuItem]
        let leaf = try #require(AXLogicProElements.menuItem(labelPath: path, runtime: runtime))
        #expect(AXLocalePolicy.allMIDITracksAsMIDIFileMenuItem.matches(
            AXHelpers.getTitle(leaf, runtime: runtime.ax), mode: .exactStrict))
        #expect(AXLogicProElements.playheadPositionSliders(runtime: runtime).count >= 2)
        let strip = try replay(#require(dump["strip"] as? Node))
        #expect(AXLogicProElements.findVolumeFader(in: strip, runtime: runtime.ax) != nil)
        #expect(AXLogicProElements.findPanControl(in: strip, runtime: runtime.ax) != nil)
        let sheet = try replay(#require(dump["new_tracks"] as? Node))
        fake.setAttribute(window, "AXSheets", [sheet])
        let signals = AccessibilityChannel.readModalSignals(runtime: runtime)
        #expect(signals.createButtonPresent)
        #expect(signals.cancelButtonPresent)
        #expect(ModalReconciliation.classify(signals) == .mandatoryNewTrack)
    }

    // Single batch for locale_compare.py. A test target keeps the offline tool on
    // the compiled matcher and parsers without adding a server command.
    @Test func localeComparisonBatch() throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALE_BATCH"] else { return }
        struct Query: Decodable {
            let canonical: String
            let variants: [String]
            let mode: String
            let texts: [String]
        }
        let input = try Data(contentsOf: URL(fileURLWithPath: path))
        let queries = try JSONDecoder().decode([String: Query].self, from: input)
        var results = [String: [String]]()
        var numbers = [String: [String: String]]()
        for (key, query) in queries {
            if ["level", "rate", "duration", "display"].contains(query.mode) {
                var parsed = [String: String]()
                for text in query.texts {
                    switch query.mode {
                    case "level": parsed[text] = AccessibilityChannel.level(text).map { String($0) }
                    case "rate": parsed[text] = BounceSettings.sampleRate(of: text).map { String($0) }
                    case "duration": parsed[text] = BounceSettings.seconds(in: text).map { String($0) }
                    default: parsed[text] = OSCDisplayValue.number(text).map { String($0) }
                    }
                }
                numbers[key] = parsed
                continue
            }
            let label: AXLocalePolicy.LabelSet
            if key.hasPrefix("old.") {
                label = .init(canonical: query.canonical, variants: query.variants, rationale: key)
            } else {
                label = try #require(AXLocalePolicy.allLabelSets.first {
                    $0.canonical == query.canonical && $0.variants == query.variants
                }, "Rebuild tests or regenerate the ledger for \(key)")
            }
            let modes: [String: AXLocalePolicy.MatchMode] = [
                "exact": .exact, "exact_strict": .exactStrict, "contains": .contains,
                "prefix": .prefix, "template": .template
            ]
            let mode = modes[query.mode]
            results[key] = query.texts.filter { text in
                switch query.mode {
                case "member": return label.labels.contains(text)
                case "suffix": return label.labels.contains { text.hasSuffix("- " + $0) }
                default: return mode.map { label.matches(text, mode: $0) } ?? false
                }
            }
        }
        let data = try JSONSerialization.data(withJSONObject: ["labels": results, "numbers": numbers] as [String: Any])
        try data.write(to: URL(fileURLWithPath: path + ".out"))
    }
}
