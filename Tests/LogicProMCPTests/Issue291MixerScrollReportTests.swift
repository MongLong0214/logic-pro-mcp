@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #291 live 12-28 10:18: selecting the partly hidden strip again scrolled the Mixer by 85 points, and
/// `inspect_session` answered "restored".
@Suite("#291 Mixer scroll after an inspection", .serialized)
struct Issue291MixerScrollReportTests {
    typealias Fixture = Issue965HeldSelectionAssociationTests.Fixture

    private static func place(_ f: Fixture, _ xs: [CGFloat]) {
        for (strip, x) in zip(f.strips, xs) { f.builder.setFrame(strip, x: x, y: 50, width: 73, height: 300) }
    }

    private static func fixture(withViewport: Bool) throws -> Fixture {
        let f = try Fixture(withViewport: withViewport)
        f.builder.setFrame(f.window, x: 0, y: 0, width: 400, height: 400)
        f.builder.setFrame(f.mixer, x: 0, y: 40, width: 120, height: 320)
        place(f, [0, 73])
        return f
    }

    private static func owned<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        return try await OperationTraceContext.$current.withValue(context) { try await body() }
    }

    private static func inspect(_ f: Fixture) async throws -> SessionPopulationObservation.FreshPopulation {
        try await owned {
            try await f.channel().readFreshSessionPopulation(
                request: .init(domains: [.tracks, .strips, .associations], allowUINavigation: true),
                fileReader: .unavailable, stoppingWhen: { false })
        }
    }

    @Test("A Mixer that Logic scrolled is reported and the inspection stays valid")
    func scrolledMixerIsReported() async throws {
        let f = try Self.fixture(withViewport: true)
        defer { f.removeBundle() }
        f.routingSelection = { index in if index == 0 { Self.place(f, [-85, -12]) } }
        let population = try await Self.inspect(f)
        #expect(f.selections == [1, 0])
        #expect(population.stable)
        #expect(population.selectionAssociations.count == 2)
        let effects = population.uiEffects
        #expect(effects.restoration == "partially_restored")
        #expect(effects.reason == nil)
        #expect(effects.projectStateRestored)
        #expect(effects.changed.contains("mixer_horizontal_viewport"))
        #expect(effects.mixerOriginBefore == [0, 50])
        #expect(effects.mixerOriginAfter == [-85, 50])
        let data = try JSONEncoder().encode(effects)
        let wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(wire["mixer_origin_after"] as? [Double] == [-85, 50])
    }

    @Test("A Mixer that did not move is restored and carries no origin")
    func unmovedMixerIsRestored() async throws {
        let f = try Self.fixture(withViewport: true)
        defer { f.removeBundle() }
        let population = try await Self.inspect(f)
        #expect(population.stable)
        #expect(population.uiEffects.restoration == "restored")
        #expect(population.uiEffects.mixerOriginAfter == nil)
        #expect(!population.uiEffects.changed.contains("mixer_horizontal_viewport"))
    }

    @Test("Strips that changed in another way still refuse", arguments: ["uneven", "vertical", "resized", "pane"])
    func otherLayoutChangeRefuses(change: String) async throws {
        let f = try Self.fixture(withViewport: true)
        defer { f.removeBundle() }
        f.routingSelection = { index in
            guard index == 0 else { return }
            Self.place(f, change == "uneven" ? [-85, -10] : [-85, -12])
            switch change {
            case "vertical": f.builder.setFrame(f.strips[1], x: -12, y: 51, width: 73, height: 300)
            case "resized": f.builder.setFrame(f.strips[1], x: -12, y: 50, width: 80, height: 300)
            case "pane": f.builder.setFrame(f.mixer, x: 0, y: 40, width: 100, height: 320)
            default: break
            }
        }
        let population = try await Self.inspect(f)
        #expect(f.selections == [1, 0])
        #expect(!population.stable)
        #expect(population.uiEffects.restoration == "not_restored")
        #expect(population.uiEffects.reason == "association_mixer_viewport_restoration_unverified")
        #expect(population.uiEffects.mixerOriginAfter == nil)
        #expect(!population.uiEffects.projectStateRestored)
    }

    @Test("The left end is put back by Scroll To > Audio, or the place it reached is reported",
          arguments: [CGFloat(0), -200])
    func leftEndIsPutBack(landing: CGFloat) async throws {
        let f = try Self.fixture(withViewport: false)
        defer { f.removeBundle() }
        let b = f.builder
        let view = b.element(2_910_100), root = b.element(2_910_101), scroll = b.element(2_910_102)
        let submenu = b.element(2_910_103), outputs = b.element(2_910_104), audio = b.element(2_910_105)
        let toolbar = b.element(2_910_106), controls = b.element(2_910_107)
        for (element, role, title) in [
            (view, kAXMenuButtonRole, AXLocalePolicy.viewMenuBar.canonical), (root, kAXMenuRole, ""),
            (scroll, kAXMenuItemRole, AXLocalePolicy.mixerScrollToMenuItem.canonical), (submenu, kAXMenuRole, ""),
            (outputs, kAXMenuItemRole, AXLocalePolicy.mixerScrollToOutputsMenuItem.canonical),
            (audio, kAXMenuItemRole, AXLocalePolicy.mixerTypeFilterAudio.canonical),
            (toolbar, kAXGroupRole, ""), (controls, kAXGroupRole, "")
        ] {
            b.setRole(element, role as String)
            b.setAttribute(element, kAXTitleAttribute as String, title)
            b.setAttribute(element, kAXEnabledAttribute as String, true)
            b.setAttribute(element, kAXWindowAttribute as String, f.window)
            b.setActionNames(element, [kAXPressAction as String, kAXCancelAction as String])
        }
        b.setChildren(outputs, []); b.setChildren(audio, [])
        b.setChildren(submenu, [outputs, audio]); b.setChildren(scroll, [submenu])
        b.setChildren(root, [scroll]); b.setChildren(view, [])
        b.setChildren(toolbar, [view]); b.setChildren(controls, [toolbar])
        b.setChildren(f.window, b.makeAXRuntime().children(f.window) + [controls])
        f.routingAction = { element, action in
            guard action == kAXPressAction as String else { return false }
            if CFEqual(element, view) { f.builder.setChildren(view, [root]); return true }
            guard CFEqual(element, audio) else {
                Issue.record("Only Scroll To > Audio may be chosen"); return false
            }
            Self.place(f, [landing, landing + 73])
            f.builder.setChildren(view, [])
            return true
        }
        let effects = try await Self.owned {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let before = try #require(held.mixerLayout())
            Self.place(f, [-85, -12])
            var effects = SessionPopulationObservation.UIEffects(navigationPerformed: true, restoration: "restored")
            let accepted = await held.settleMixerScroll(from: before, firstStripIsAudio: true, effects: &effects,
                referenceIsCurrent: { true }, stoppingWhen: { false })
            #expect(accepted)
            return effects
        }
        #expect(f.selections.isEmpty, "Scrolling back selects nothing")
        #expect(effects.changed.contains("mixer_scroll_to_audio"))
        #expect(effects.reason == nil)
        #expect(effects.restoration == (landing == 0 ? "restored" : "partially_restored"))
        #expect(effects.mixerOriginAfter == (landing == 0 ? nil : [-200, 50]))
    }
}
