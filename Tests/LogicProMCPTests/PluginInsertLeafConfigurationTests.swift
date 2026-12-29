@preconcurrency import ApplicationServices
import Foundation
import Testing

@testable import LogicProMCP

/// #855 — the last segment of a configured plug-in menu path is the CHANNEL CONFIGURATION, and that
/// belongs to the strip rather than to the request.
///
/// Measured 2026-09-12 against live Logic 12.3: on a mono audio track the `Compressor` submenu
/// offers exactly `["Mono"]`, so all four configured paths — each ending in `Stereo` or `스테레오` —
/// missed the leaf, and `insert_plugin` refused to insert a plug-in that was sitting right there.
/// The same paths walk end to end on a stereo strip, which is why the original report could
/// truthfully say "the path demonstrably exists" while the product was truthfully failing: the two
/// sentences were about different strips.
@Suite("#855 plug-in insert leaf is the strip's configuration")
struct PluginInsertLeafConfigurationTests {
    // MARK: - which leaf gets pressed

    @Test("the caller's preference wins when the strip offers it")
    func preferenceWinsWhenOffered() {
        #expect(
            AccessibilityChannel.leafChoice(preferred: "Stereo", offered: ["Stereo", "Dual Mono"])
                == "Stereo"
        )
    }

    /// The measured regression. A single-item menu has no choice in it, so refusing would be
    /// refusing on a technicality — and that is exactly what the product did.
    @Test("a mono strip's single configuration is taken even though Stereo was asked for")
    func singleOfferedConfigurationIsTaken() {
        #expect(AccessibilityChannel.leafChoice(preferred: "Stereo", offered: ["Mono"]) == "Mono")
        #expect(AccessibilityChannel.leafChoice(preferred: "스테레오", offered: ["Mono"]) == "Mono")
    }

    /// Several configurations and none of them the requested one is NOT a free choice. Picking the
    /// first would be choosing a channel layout on the operator's behalf, silently, on a mutation
    /// that is not undoable from their seat.
    @Test("several unrequested configurations refuse rather than picking one")
    func severalUnrequestedConfigurationsRefuse() {
        #expect(
            AccessibilityChannel.leafChoice(
                preferred: "Stereo", offered: ["Mono", "Mono->Stereo", "Dual Mono"]
            ) == nil
        )
    }

    /// An empty leaf menu is not a single choice. Guarded explicitly because `offered.count == 1`
    /// and `offered.isEmpty` are one typo apart, and the empty case is what an unreadable menu
    /// produces — the failure mode that must never resolve to a press.
    @Test("an empty leaf menu resolves to nothing, not to a press")
    func emptyLeafMenuRefuses() {
        #expect(AccessibilityChannel.leafChoice(preferred: "Stereo", offered: []) == nil)
    }

    // MARK: - #871: the caller may name the configuration

    /// The case that was unreachable before. Measured live on a mono strip: Gain offers
    /// `["Mono", "Mono->Stereo"]`, neither is the spec's preferred `Stereo`, so the operation
    /// refused and the caller had no way to express a choice.
    @Test("a requested configuration reaches a strip that offers several and none preferred")
    func requestedConfigurationUnlocksTheRefusedCase() {
        let offered = ["Mono", "Mono->Stereo"]
        #expect(AccessibilityChannel.leafChoice(preferred: "Stereo", offered: offered) == nil)
        #expect(
            AccessibilityChannel.leafChoice(preferred: "Stereo", offered: offered, requested: "Mono")
                == "Mono"
        )
        #expect(
            AccessibilityChannel.leafChoice(
                preferred: "Stereo", offered: offered, requested: "Mono->Stereo"
            ) == "Mono->Stereo"
        )
    }

    /// A requested value the strip does not offer FAILS CLOSED. Falling back to the preference — or
    /// to a single entry — would hand the caller a channel layout they did not ask for, which is the
    /// same harm the refusal exists to prevent, arrived at from the opposite direction.
    @Test("a requested configuration the strip lacks is refused, not quietly replaced")
    func requestedConfigurationThatIsNotOfferedFailsClosed() {
        #expect(
            AccessibilityChannel.leafChoice(
                preferred: "Stereo", offered: ["Stereo", "Dual Mono"], requested: "Mono"
            ) == nil
        )
        // Including when the strip offers exactly one — the single-entry shortcut must not override
        // an explicit request, or naming a configuration would be less safe than omitting it.
        #expect(
            AccessibilityChannel.leafChoice(
                preferred: "Stereo", offered: ["Mono"], requested: "Stereo"
            ) == nil
        )
    }

    /// The request outranks the spec's preference when the strip offers both. A caller who names a
    /// layout means it.
    @Test("the request outranks the preference when both are on offer")
    func requestOutranksPreference() {
        #expect(
            AccessibilityChannel.leafChoice(
                preferred: "Stereo", offered: ["Stereo", "Dual Mono"], requested: "Dual Mono"
            ) == "Dual Mono"
        )
    }

    /// An empty or absent request is not a request. Both spellings reach the unchanged behaviour,
    /// because a dispatcher trimming whitespace can turn `"  "` into `""` and that must not become
    /// a configuration nothing offers.
    @Test("an absent or empty request leaves the previous behaviour exactly as it was")
    func absentRequestIsNotARequest() {
        #expect(
            AccessibilityChannel.leafChoice(preferred: "Stereo", offered: ["Mono"], requested: nil)
                == "Mono"
        )
        #expect(
            AccessibilityChannel.leafChoice(preferred: "Stereo", offered: ["Mono"], requested: "")
                == "Mono"
        )
    }

    // MARK: - what the failure says

    /// Every one of these used to be the sentence "plugin menu selection failed". Finding the real
    /// cause needed a replication of the walk against the live tree, because the response could not
    /// tell a wrong category name from a configuration the strip does not have.
    @Test("the three failures are distinguishable by label")
    func failuresAreDistinguishable() {
        let root = AccessibilityChannel.MenuSelectionOutcome.rootMenuNotFound
        let leaf = AccessibilityChannel.MenuSelectionOutcome.noPathWalked([
            .leafMissing(wanted: "Stereo", offered: ["Mono"]),
        ])
        let segment = AccessibilityChannel.MenuSelectionOutcome.noPathWalked([
            .segmentMissing("다이내믹스"),
        ])

        #expect(AccessibilityChannel.menuFailureLabel(root) == "root_menu_not_found")
        #expect(AccessibilityChannel.menuFailureLabel(leaf) == "leaf_not_offered_by_this_strip")
        #expect(AccessibilityChannel.menuFailureLabel(segment) == "no_path_segment_matched")
        #expect(Set([
            AccessibilityChannel.menuFailureLabel(root),
            AccessibilityChannel.menuFailureLabel(leaf),
            AccessibilityChannel.menuFailureLabel(segment),
        ]).count == 3)
    }

    /// The real attempt list mixes endings: the Korean-category paths miss a segment while the
    /// English ones reach the leaf. The label must report the ending that carries information —
    /// reaching the leaf PROVES the category walked, so a leafMissing anywhere outranks a
    /// segmentMissing.
    @Test("a leaf that was reached outranks a category that did not match")
    func leafOutranksSegmentInAMixedAttemptList() {
        let mixed = AccessibilityChannel.MenuSelectionOutcome.noPathWalked([
            .leafMissing(wanted: "스테레오", offered: ["Mono"]),
            .leafMissing(wanted: "Stereo", offered: ["Mono"]),
            .segmentMissing("다이내믹스"),
            .segmentMissing("다이내믹스"),
        ])
        #expect(AccessibilityChannel.menuFailureLabel(mixed) == "leaf_not_offered_by_this_strip")
        #expect(AccessibilityChannel.menuLeafOffered(mixed) == ["Mono"])
    }

    @Test("the hint names what the strip offered, not what was asked for")
    func hintNamesWhatTheStripOffered() throws {
        let spec = try #require(AccessibilityChannel.pluginInsertSpec(named: "Compressor"))
        let hint = AccessibilityChannel.menuSelectionHint(
            .noPathWalked([.leafMissing(wanted: "Stereo", offered: ["Mono"])]),
            spec: spec
        )
        #expect(hint.contains("Compressor"))
        #expect(hint.contains("Mono"))
        // The point of the sentence, not just its contents: a reader has to learn WHOSE property
        // the missing segment is, or they will go on believing the menu path is wrong.
        #expect(hint.lowercased().contains("channel configuration"))
        // #871 — the refusal has to say how to get past it, or a caller learns only that they
        // cannot proceed. The legal values are already in the hint; this is the verb.
        #expect(hint.contains("configuration"))
    }

    @Test("a root that never opened says so instead of blaming the path")
    func rootNotFoundHintDoesNotBlameThePath() throws {
        let spec = try #require(AccessibilityChannel.pluginInsertSpec(named: "Compressor"))
        let hint = AccessibilityChannel.menuSelectionHint(.rootMenuNotFound, spec: spec)
        #expect(hint.contains("never opened"))
        #expect(!hint.contains("Dynamics"))
    }

    /// The success envelope reports the configuration PRESSED, not the one requested. Without this
    /// the whole behaviour is invisible on the wire: a mono insert and a stereo insert would be
    /// indistinguishable, and the live run could not tell a fixed product from one that got lucky.
    @Test("a success names the configuration that was pressed, not the one requested")
    func successNamesTheChosenConfiguration() {
        #expect(
            AccessibilityChannel.menuLeafChosen(.selected(.pressed(leaf: "Mono"))) == "Mono"
        )
        #expect(
            AccessibilityChannel.menuLeafChosen(.selected(.pressed(leaf: "Stereo"))) == "Stereo"
        )
    }

    @Test("a failure names no chosen configuration")
    func failureNamesNoChosenConfiguration() {
        #expect(AccessibilityChannel.menuLeafChosen(.rootMenuNotFound).isEmpty)
        #expect(
            AccessibilityChannel.menuLeafChosen(
                .noPathWalked([.leafMissing(wanted: "Stereo", offered: ["Mono"])])
            ).isEmpty
        )
        // A press that was REFUSED is not a press. Guarded separately because `.pressRefused`
        // carries a leaf name and would read as a choice to a `case .selected` that forgot to
        // check the inner step.
        #expect(
            AccessibilityChannel.menuLeafChosen(
                .noPathWalked([.pressRefused(leaf: "Stereo")])
            ).isEmpty
        )
    }

    @Test("offered titles are empty when no leaf menu was ever reached")
    func noLeafReachedOffersNothing() {
        #expect(AccessibilityChannel.menuLeafOffered(.rootMenuNotFound).isEmpty)
        #expect(
            AccessibilityChannel.menuLeafOffered(
                .noPathWalked([.segmentMissing("Dynamics")])
            ).isEmpty
        )
    }

    /// Every stock spec ends its paths in a channel configuration. Pinned so a later spec added with
    /// a plug-in name in the last position — which would make `leafChoice`'s single-item rule press
    /// an arbitrary configuration — is caught here rather than live.
    @Test("every configured spec ends its paths in a channel configuration")
    func everySpecEndsInAConfiguration() throws {
        // Was a hand-written set of five. It covered two languages, so a path whose leaf was any
        // of the other eight would have failed this case rather than passing it -- the guard would
        // have refused the fix. The set is the LabelSet now, which is the same thing the paths are
        // built from, so this asserts the SHAPE (a path ends in a configuration) rather than
        // re-stating a vocabulary that has somewhere else to live.
        let configurations = Set(AXLocalePolicy.pluginFormatStereo.labels)
        for name in ["Gain", "Compressor", "Channel EQ"] {
            let spec = try #require(AccessibilityChannel.pluginInsertSpec(named: name))
            #expect(!spec.menuPaths.isEmpty, "\(name)")
            for path in spec.menuPaths {
                let last = try #require(path.last)
                #expect(configurations.contains(last), "\(name): path ends in \(last)")
            }
        }
    }

    // MARK: - #1618: data-driven stock Audio FX specs

    @Test("DeEsser 2 and ChromaVerb resolve to category > name > format leaf, in every locale's leaf")
    func stockEffectsResolveToMenuPaths() throws {
        let deesser = try #require(AccessibilityChannel.pluginInsertSpec(named: "deesser 2"))
        #expect(deesser.canonicalName == "DeEsser 2")
        #expect(deesser.menuPaths.contains(["Dynamics", "DeEsser 2", "Stereo"]))
        #expect(deesser.menuPaths.contains(["Dynamics", "DeEsser 2", "스테레오"]))
        let verb = try #require(AccessibilityChannel.pluginInsertSpec(named: "ChromaVerb"))
        #expect(verb.menuPaths.contains(["Reverb", "ChromaVerb", "Stereo"]))
        #expect(verb.menuPaths.count == AXLocalePolicy.pluginFormatStereo.labels.count)
        let expected = [
            "Pitch Correction": "Pitch", "Pitch Shifter": "Pitch", "Space Designer": "Reverb",
            "Tape Delay": "Delay",
        ]
        for (name, category) in expected {
            let spec = try #require(AccessibilityChannel.pluginInsertSpec(named: name))
            #expect(spec.menuPaths.allSatisfy { $0.dropLast() == [category, name] })
        }
    }

    @Test("Gain, Compressor and Channel EQ keep exactly the paths they had")
    func originalThreeKeepTheirPaths() throws {
        let leaves = AXLocalePolicy.pluginFormatStereo.labels
        let gain = try #require(AccessibilityChannel.pluginInsertSpec(named: "Gain"))
        #expect(gain.menuPaths == leaves.map { ["Utility", "Gain", $0] })
        let compressor = try #require(AccessibilityChannel.pluginInsertSpec(named: "Compressor"))
        #expect(compressor.menuPaths == leaves.map { ["Dynamics", "Compressor", $0] })
        let eq = try #require(AccessibilityChannel.pluginInsertSpec(named: "channeleq"))
        #expect(eq.menuPaths == leaves.map { ["Channel EQ", $0] } + leaves.map { ["EQ", "Channel EQ", $0] })
    }

    @Test("a name the canon has not measured refuses")
    func unmeasuredNamesRefuse() {
        // In the catalog, but with no row in the plug-in name canon.
        #expect(AccessibilityChannel.pluginInsertSpec(named: "ChromaGlow") == nil)
        #expect(AccessibilityChannel.pluginInsertSpec(named: "Quantec Room Simulator") == nil)
        // Not in the catalog at all, and an instrument.
        #expect(AccessibilityChannel.pluginInsertSpec(named: "Totally Made Up") == nil)
        #expect(AccessibilityChannel.pluginInsertSpec(named: "Alchemy") == nil)
        #expect(AccessibilityChannel.pluginInsertSpec(named: "  ") == nil)
    }
}

/// 13.0.1, 2026-12-29: the root of the plug-in menu lists the effects used last beside the categories.
@Test func aRecentEffectDoesNotHideTheCategoryOfTheSameName() {
    let b = FakeAXRuntimeBuilder()
    var next = 61_000
    func menu(_ items: [(String, AXUIElement?)]) -> AXUIElement {
        next += 1
        let menu = b.element(next)
        b.setRole(menu, kAXMenuRole as String)
        b.setChildren(menu, items.map { title, submenu in
            next += 1
            let item = b.element(next)
            b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            b.setChildren(item, submenu.map { [$0] } ?? [])
            return item
        })
        return menu
    }
    let formats = (0..<4).map { _ in menu([("Stereo", nil), ("Dual Mono", nil)]) }
    let collection = menu([("Vintage Tube EQ", formats[3])])
    let root = menu([("Distortion", formats[0]), ("Tuner", nil), ("Distortion", menu([("Overdrive", formats[1])])),
                     ("EQ", menu([("Channel EQ", formats[2]), ("Vintage EQ Collection", collection)]))])
    func find(_ path: [String]) -> (AXUIElement?, AccessibilityChannel.MenuPathOutcome) {
        var failure = AccessibilityChannel.MenuPathOutcome.segmentMissing("")
        let found = AccessibilityChannel.pluginFormatMenu(path[...], in: root, runtime: b.makeAXRuntime(), failure: &failure)
        return (found, failure)
    }
    #expect(find(["Distortion", "Overdrive"]).0 == formats[1])
    #expect(find(["EQ", "Channel EQ"]).0 == formats[2])
    #expect(find(["EQ", "Vintage Tube EQ"]).0 == formats[3], "one menu deeper")
    #expect(find(["EQ", "Vintage Mono EQ"]).1 == .segmentMissing("Vintage Mono EQ"))
    #expect(find(["Filter", "AutoFilter"]).1 == .segmentMissing("Filter"))
    #expect(find(["Tuner", "Tuner"]).1 == .submenuNeverAppeared("Tuner"))
}
