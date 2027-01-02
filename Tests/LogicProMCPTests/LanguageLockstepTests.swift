import Foundation
import Testing
@testable import LogicProMCP

/// Every decision of an English run, asked again with the text Logic shows in its place in nine other languages.
/// `Scripts/language_pairs.py` makes the pairs and says how. Without `LPM_LANGUAGE_PAIRS` a pair in German stands for them.
enum LanguageLockstep {
    struct Pairs: Decodable {
        let decisions: [Decision]
        /// The calls of each row of the command table, and the calls that compared two texts of Logic with each other.
        let rows, compared: [String: [String]]
        /// The texts a call read, by language, that no decision in the trace has seen.
        let unasked: [String: [String: [String]]]
    }

    struct Decision: Decodable {
        struct Shown: Decodable {
            let how: String
            /// One of them is what Logic shows; every spelling inside one has to be understood.
            let alternatives: [[String]]
        }
        let kind, name, canonical, mode, text: String
        let variants, operations: [String]
        let shown: [String: Shown]
    }

    enum Verdict: String { case proved = "PROVED", diverges = "DIVERGES", unknown = "UNKNOWN" }

    /// The functions that turn a shown text into a value, by their name in the trace.
    static let functions: [String: @Sendable (String, String) -> Any?] = [
        "classifyOutputLabel": { text, _ in RoutingGraphPublication.classifyOutputLabel(text) },
        "outputSlot": { text, _ in OutputAssignment.observed(slotLabel: text) },
        "busMenuItem": { text, _ in OutputAssignment.busNumber(ofMenuItemTitle: text) },
        "sendNumber": { text, _ in AuxBus.sendNumber(text) },
        "inputMenuTitle": { text, _ in InputAssignment.classifiedMenuTitle(text) },
        "sideChainSource": { text, _ in SideChainSource.read(text) },
        "leadingNumber": { text, _ in SliderIncrementWalk.leadingNumber(in: text)?.number },
        "level": { text, _ in AccessibilityChannel.level(text) },
        "regionBars": { text, _ in AccessibilityChannel.parseRegionBars(from: text) },
        "chordNoteIndex": { text, _ in AccessibilityChannel.chordNoteIndex(AXLocalePolicy.chordNoteSymbol(text)) },
        "chordNoteSymbol": { text, _ in AccessibilityChannel.chordNoteIndex(AXLocalePolicy.chordNoteSymbol(text)) },
        "chordName": { text, _ in AccessibilityChannel.chordName(fromGroupDescription: text) },
        "settingPopupValue": { text, _ in AXLocalePolicy.matchesSettingPopupValue(text) },
        "regionNameWithoutMute": { text, _ in AXLocalePolicy.regionNameWithoutMute(text) },
        "markerListItemCount": { text, _ in AXLogicProElements.parseMarkerListItemCount(text) },
        "markerListPosition": { text, _ in AXLogicProElements.parseMarkerListPosition(text) },
        "clockTime": { text, _ in AXValueExtractors.valueLooksLikeAClockTime(text) },
        "sendMode": { text, _ in AccessibilityChannel.SendMode.fromMenuTitle(text) },
        "bounceNumber": { text, _ in BounceSettings.number(in: text) },
        "bounceSeconds": { text, _ in BounceSettings.seconds(in: text) },
        "tempo": { text, _ in TempoMapAX.shownTempo(text) },
        "tempoListItemCount": { text, _ in TempoMapAX.leadingASCIIInteger(in: text) },
        "eventListPosition": { text, _ in EventListReadbackCollector.bbtValues(text) },
        "eventListNoteStatus": { text, locale in AXLocalePolicy.eventListNoteStatus(locale: locale) == text },
        "eventCount": { text, locale in
            SavedEventTiming.eventCountMatches(text, total: Int(text.filter { $0.isASCII && $0.isNumber }) ?? -1, locale: locale)
        },
        "flexPitchTrackName": { text, _ in FlexPitchLive.trackName(text) },
        // Identifier and title of one item, on two lines.
        "quantizeItem": { text, _ in
            let both = text.components(separatedBy: "\n")
            return AccessibilityChannel.isGridItem(both[1], identifier: both[0])
                || AccessibilityChannel.isTranslatedCommand(both[1], identifier: both[0])
        },
        "arrangeWindowTitle": { text, _ in AccessibilityChannel.arrangeWindowTitleComponents(text)?.projectName },
    ]

    static func answer(_ decision: Decision, _ text: String, _ locale: String) -> String {
        if decision.kind == "labels" {
            let set = AXLocalePolicy.LabelSet(canonical: decision.canonical, variants: decision.variants, rationale: "")
            switch decision.mode {
            case "containsAny": return "\(set.containsAny(in: text))"
            case "containsNormalized": return "\(set.containsNormalized(text))"
            case "hasPrefixAny": return "\(set.hasPrefixAny(text))"
            case "prefix": return "\(set.matches(text, mode: .prefix))"
            case "contains": return "\(set.matches(text, mode: .contains))"
            case "exactStrict": return "\(set.matches(text, mode: .exactStrict))"
            case "template": return "\(set.matches(text, mode: .template))"
            default: return "\(set.matches(text, mode: .exact))"
            }
        }
        guard let function = functions[decision.name] else { return "no function \(decision.name)" }
        guard let value = function(text, locale) else { return "nil" }
        // A name cut out of the text ("Audio 3") is the same answer when it is cut out of the other text.
        if let name = value as? String, name.contains(where: \.isLetter), text.contains(name) {
            return name == text ? "the whole text" : "a part of the text"
        }
        return "\(value)"
    }

    static func judge(_ decision: Decision, _ locale: String) -> Verdict {
        guard let shown = decision.shown[locale], !shown.alternatives.isEmpty else { return .unknown }
        let wanted = answer(decision, decision.text, "en-US")
        let right = shown.alternatives.filter { spellings in spellings.allSatisfy { answer(decision, $0, locale) == wanted } }
        return right.count == shown.alternatives.count ? .proved : right.isEmpty ? .diverges : .unknown
    }

    static let pairsFile = ProcessInfo.processInfo.environment["LPM_LANGUAGE_PAIRS"]

    /// What `language_pairs.py` writes, for one value: the sample of a run without `LPM_LANGUAGE_PAIRS`.
    static let sample = """
    {"decisions": [{"kind": "parse", "name": "level", "canonical": "", "mode": "", "text": "-6.0 dB", "variants": [],
                    "operations": ["mixer.set_volume"],
                    "shown": {"de-DE": {"how": "no words", "alternatives": [["-6.0 dB", "-6,0 dB"]]}}}],
     "rows": {"mixer.set_volume": ["mixer.set_volume"], "edit.undo": ["edit.undo"]}, "compared": {"edit.undo": []},
     "unasked": {}}
    """
}

@Suite struct LanguageLockstepTests {
    @Test("The decisions of the English run come out the same in every language")
    func everyLanguage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("language-pairs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = LanguageLockstep.pairsFile ?? folder.appendingPathComponent("pairs.json").path
        if LanguageLockstep.pairsFile == nil {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try LanguageLockstep.sample.write(toFile: path, atomically: true, encoding: .utf8)
        }
        let pairs = try JSONDecoder().decode(LanguageLockstep.Pairs.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let decisions = pairs.decisions
        #expect(!decisions.isEmpty)
        var counts: [String: [String: Int]] = [:]
        var open: [[String: Any]] = []
        var unproved: [String: Set<String>] = [:]
        for decision in decisions {
            for (locale, shown) in decision.shown {
                let verdict = LanguageLockstep.judge(decision, locale)
                counts[locale, default: [:]][verdict.rawValue, default: 0] += 1
                guard verdict != .proved else { continue }
                unproved[locale, default: []].formUnion(decision.operations)
                open.append(["verdict": verdict.rawValue, "locale": locale, "kind": decision.kind, "name": decision.name,
                             "mode": decision.mode, "text": decision.text, "how": shown.how, "operations": decision.operations,
                             "answer": LanguageLockstep.answer(decision, decision.text, "en-US"),
                             "shown": shown.alternatives.prefix(8).map { spellings in
                                 spellings.map { [$0, LanguageLockstep.answer(decision, $0, locale)] }
                             }])
            }
        }
        var live: [String: [String]] = [:]
        for (locale, count) in counts.sorted(by: { $0.key < $1.key }) {
            let calls = unproved[locale, default: []].union(pairs.compared.keys)
                .union(pairs.unasked.filter { $0.value[locale] != nil }.keys)
            let rows = pairs.rows.filter { !calls.isDisjoint(with: $0.value) }.keys.sorted()
            live[locale] = rows
            print("\(locale): " + ["PROVED", "DIVERGES", "UNKNOWN"].map { "\($0) \(count[$0] ?? 0)" }.joined(separator: ", ")
                + "; \(rows.count) of \(pairs.rows.count) rows run live")
        }
        try JSONSerialization.data(withJSONObject: live, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: URL(fileURLWithPath: path + ".live.json"))
        try JSONSerialization.data(withJSONObject: open, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: URL(fileURLWithPath: path + ".open.json"))
        let faults = open.filter { $0["verdict"] as? String == "DIVERGES" }.count
        #expect(faults == 0, "see \(path).open.json")
        if LanguageLockstep.pairsFile == nil { #expect(live == ["de-DE": ["edit.undo"]]) }
    }

    @Test("The judge tells a known word, an unknown word and an undecided one apart")
    func judgeOfLabels() {
        func mute(_ variants: [String], _ alternatives: [[String]]) -> LanguageLockstep.Verdict {
            LanguageLockstep.judge(.init(kind: "labels", name: "", canonical: "Mute", mode: "exact", text: "Mute", variants: variants,
                                         operations: [], shown: ["de-DE": .init(how: "row", alternatives: alternatives)]), "de-DE")
        }
        #expect(mute(["Stumm", "Ton aus"], [["Stumm"], ["Ton aus"]]) == .proved)
        #expect(mute(["Ton aus"], [["Stumm"], ["Ton aus"]]) == .unknown)
        #expect(mute(["Ton aus"], [["Stumm"]]) == .diverges)
        #expect(mute(["Ton aus"], []) == .unknown)
    }

    @Test("A value has to be read from every spelling")
    func judgeOfValues() {
        func verdict(_ function: String, _ text: String, _ spellings: [String], _ locale: String) -> LanguageLockstep.Verdict {
            LanguageLockstep.judge(.init(kind: "parse", name: function, canonical: "", mode: "", text: text, variants: [], operations: [],
                                         shown: [locale: .init(how: "no words", alternatives: [spellings])]), locale)
        }
        #expect(verdict("tempo", "120.0000", ["120.0000", "120,0000"], "fr-FR") == .proved)
        #expect(verdict("level", "-6.0 dB", ["-6.0 dB", "-6,0 dB"], "de-DE") == .proved)
        #expect(verdict("eventCount", "2 Events", ["2 évènements"], "fr-FR") == .proved)
        #expect(verdict("eventListNoteStatus", "Note", ["Notes"], "fr-FR") == .diverges)
    }
}
