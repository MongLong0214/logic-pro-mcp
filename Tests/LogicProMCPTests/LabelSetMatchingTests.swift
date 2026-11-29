import Foundation
import Testing
@testable import LogicProMCP

/// The send-path census asks `LabelSet` about the same few hundred strings thousands of times. The
/// answers it gives must be exactly what the Foundation matchers gave.
@Suite("LabelSet matching equivalence")
struct LabelSetMatchingTests {
    private static let sets: [AXLocalePolicy.LabelSet] = [
        AXLocalePolicy.LabelSet(canonical: "Mixer", variants: ["믹서", "Mischpult"], rationale: "test"),
        AXLocalePolicy.LabelSet(canonical: "  Inspector ", variants: ["인스펙터", "Inspector"], rationale: "test"),
        AXLocalePolicy.LabelSet(canonical: "Mixer", variants: [], rationale: "test"),
    ]
    private static let texts = ["", " ", "mixer", "MIXER panel", "the Mixer", "믹서", "채널 믹서 영역", "MISCHPULT",
        "Misch pult", "inspector help", "  Mixer  ", "Mixer\tAREA", "ín spector", "Éinspector", "мixer", "mix"]

    @Test(arguments: sets, texts)
    func containsAnyMatchesTheFoundationSearch(set: AXLocalePolicy.LabelSet, text: String) {
        let expected = set.labels.contains { text.range(of: $0, options: [.caseInsensitive]) != nil }
        #expect(set.containsAny(in: text) == expected)
        #expect(set.containsAny(in: text) == expected, "a remembered answer is the same answer")
    }

    @Test(arguments: sets, texts)
    func containsNormalizedMatchesTheNormalizedComparison(set: AXLocalePolicy.LabelSet, text: String) {
        let normalized = AXLocalePolicy.LabelSet.normalize(text)
        let expected = !normalized.isEmpty && set.labels.contains { AXLocalePolicy.LabelSet.normalize($0) == normalized }
        #expect(set.containsNormalized(text) == expected)
        #expect(set.containsNormalized(text) == expected)
    }

    @Test func setsThatShareACanonicalButNotTheirVariantsDoNotShareAnswers() {
        let wide = Self.sets[0], narrow = Self.sets[2]
        #expect(wide.containsAny(in: "믹서"))
        #expect(!narrow.containsAny(in: "믹서"), "the remembered answer is keyed by the whole label set")
    }
}
