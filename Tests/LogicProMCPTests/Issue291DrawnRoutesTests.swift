@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #291 live 12-28 12:55: both returns of the fixture stood outside the Mixer's view, had never been drawn
/// and came back as input "unreadable" and output "output" (LB-204).
@Suite("#291 Routes of strips outside the Mixer's view", .serialized)
struct Issue291DrawnRoutesTests {
    typealias Fixture = Issue965HeldSelectionAssociationTests.Fixture
    typealias Channel = AccessibilityChannel

    /// Two strips; the second is half outside the view and shows the generic output caption until it is drawn.
    private final class Mixer: @unchecked Sendable {
        let f: Fixture
        let output: AXUIElement
        private(set) var scrolls: [String] = []

        init(draws: Bool, lands: CGFloat = 0) throws {
            let f = try Fixture(withViewport: true), b = f.builder
            self.f = f
            output = b.element(2_911_100)
            b.setFrame(f.window, x: 0, y: 0, width: 400, height: 400)
            b.setFrame(f.mixer, x: 0, y: 40, width: 120, height: 320)
            Self.place(f, 0)
            b.setButton(output, description: "output", help: "Output slot. Choose the channel strip output.",
                        x: 80, y: 60, width: 60, height: 20)
            b.setChildren(output, [])
            b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [output])
            let view = b.element(2_911_101), root = b.element(2_911_102), scroll = b.element(2_911_103)
            let submenu = b.element(2_911_104), outputs = b.element(2_911_105), audio = b.element(2_911_106)
            let toolbar = b.element(2_911_107), controls = b.element(2_911_108)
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
            f.routingAction = { [unowned self] element, action in
                guard action == kAXPressAction as String else { return false }
                if CFEqual(element, view) { self.f.builder.setChildren(view, [root]); return true }
                let end = CFEqual(element, outputs) ? "outputs" : CFEqual(element, audio) ? "audio" : nil
                guard let end else { Issue.record("Only the Mixer's own Scroll To may be used"); return false }
                self.scrolls.append(end)
                Self.place(self.f, end == "outputs" ? -26 : lands)
                if draws, end == "outputs" {
                    self.f.builder.setAttribute(self.output, kAXDescriptionAttribute as String, "Stereo Output")
                }
                self.f.builder.setChildren(view, [])
                return true
            }
        }

        static func place(_ f: Fixture, _ x: CGFloat) {
            for (i, strip) in f.strips.enumerated() {
                f.builder.setFrame(strip, x: x + CGFloat(i) * 73, y: 50, width: 73, height: 300)
            }
        }
    }

    private static func owned<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        return try await OperationTraceContext.$current.withValue(context) { try await body() }
    }

    private static func inspect(_ f: Fixture, navigation: Bool = true,
                                domains: [SessionPopulationObservation.Domain] = [.tracks, .strips, .associations])
        async throws -> SessionPopulationObservation.FreshPopulation {
        try await owned {
            try await f.channel().readFreshSessionPopulation(request: .init(domains: domains, allowUINavigation: navigation),
                fileReader: .unavailable, stoppingWhen: { false })
        }
    }

    @Test("A permitted inspection shows an undrawn strip once and returns the view", arguments: [true, false])
    func undrawnStripIsDrawnOnce(draws: Bool) async throws {
        let m = try Mixer(draws: draws)
        defer { m.f.removeBundle() }
        let population = try await Self.inspect(m.f)
        #expect(population.stable)
        #expect(m.scrolls == ["outputs", "audio"], "One visit, whether it helped or not")
        #expect(population.strips?.last?.output == (draws ? "Stereo Output" : "output"))
        #expect(population.uiEffects.attempted.contains("mixer_scroll_to_output"))
        #expect(population.uiEffects.restoration == "restored")
        #expect(population.uiEffects.mixerOriginAfter == nil)
    }

    @Test("Without permission nothing is scrolled")
    func passiveInspectionDoesNotScroll() async throws {
        let m = try Mixer(draws: true)
        defer { m.f.removeBundle() }
        let population = try await Self.inspect(m.f, navigation: false)
        #expect(m.scrolls.isEmpty)
        #expect(!population.uiEffects.navigationPerformed)
        #expect(population.strips?.last?.output == "output")
    }

    @Test("A view that does not come back is reported where it stands")
    func unreturnedViewIsReported() async throws {
        let m = try Mixer(draws: true, lands: -10)
        defer { m.f.removeBundle() }
        let effects = try await Self.inspect(m.f).uiEffects
        #expect(effects.restoration == "partially_restored")
        #expect(effects.changed.contains("mixer_horizontal_viewport"))
        #expect(effects.mixerOriginBefore == [0, 50])
        #expect(effects.mixerOriginAfter == [-10, 50])
    }

    @Test("Only a missing route of a strip outside the view asks for a visit")
    func onlyHiddenMissingRoutesCount() throws {
        let m = try Mixer(draws: true), b = m.f.builder
        defer { m.f.removeBundle() }
        let ax = b.makeAXRuntime()
        #expect(Channel.hiddenStripLacksRoute(in: m.f.mixer, runtime: ax))
        b.setAttribute(m.output, kAXDescriptionAttribute as String, "Bus 1")
        #expect(!Channel.hiddenStripLacksRoute(in: m.f.mixer, runtime: ax))
        b.setAttribute(m.output, kAXDescriptionAttribute as String, "output")
        b.setFrame(m.f.mixer, x: 0, y: 40, width: 200, height: 320)
        #expect(!Channel.hiddenStripLacksRoute(in: m.f.mixer, runtime: ax))
    }

    /// 13.0.1, 12-29: after tracks.select and a scroll of the Mixer the focus stood on the Mixer's own group. The
    /// inspection of the selection took that group's nine children for the strips and found no pair for the track.
    @Test("The selection is inspected also while the Mixer's own group holds the focus")
    func selectionIsReadWithTheFocusOnTheMixerGroup() async throws {
        let f = try Fixture(withViewport: true), b = f.builder
        let pane = b.element(2_911_500), toolbar = b.element(2_911_501)
        for group in [pane, toolbar] {
            b.setRole(group, kAXGroupRole as String)
            b.setAttribute(group, kAXDescriptionAttribute as String, "Mixer")
            b.setAttribute(group, kAXWindowAttribute as String, f.window)
        }
        b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
        b.setChildren(toolbar, []); b.setChildren(pane, [toolbar, f.mixer])
        b.setChildren(f.window, [f.rail, pane, b.element(1_965_720), f.scroll])
        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, pane)
        f.routingRead = { element, attribute in
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                f.builder.setAttribute(f.app, attribute, pane)
            }
        }
        f.routingReadResult = { element, attribute in
            CFEqual(element, pane) && ["AXValue", "AXSelectedText", "AXNumberOfCharacters", "AXInsertionPointLineNumber"].contains(attribute)
                ? .failure(.init(raw: AXError.attributeUnsupported.rawValue)) : nil
        }
        f.selectionKeepsPassiveRailFocus = true
        let fresh = try await Self.owned {
            try await f.channel().readFreshSessionPopulation(
                request: .init(scope: .selection, domains: [.tracks, .strips, .associations], allowUINavigation: true),
                fileReader: .unavailable, stoppingWhen: { false })
        }
        #expect(!fresh.selectionAssociations.isEmpty)
        #expect(fresh.selectionAssociations.allSatisfy { pair in f.strips.contains { CFEqual($0, pair.strip.strip) } })
    }

    /// 13.0.1, 12-29: selecting the track drew two strips at the edge of the view in the middle of an inspection.
    @Test("A strip that is drawn during the inspection may name its inserts, and no named insert may change",
          arguments: ["drawn", "renamed", "gone", "bypassed", "only_inserts"])
    func drawnStripNamesItsInserts(change: String) {
        let b = FakeAXRuntimeBuilder()
        let owner = AXMixerStripBinding.Binding(window: b.element(1), mixer: b.element(2), strip: b.element(3), document: "file:///tmp/A.logicx/")
        var before = ChannelStripState(trackIndex: 0)
        before.physicalBinding = owner
        before.output = change == "only_inserts" ? "Stereo Output" : "output"
        before.plugins = [.init(index: 0, name: "audio plug-in", isBypassed: false), .init(index: 1, name: "Gain", isBypassed: false)]
        var after = before
        after.output = "Stereo Output"
        after.plugins = [.init(index: 0, name: "Channel EQ", isBypassed: true),
                         .init(index: 1, name: change == "renamed" ? "Compressor" : "Gain", isBypassed: change == "bypassed")]
        if change == "gone" { after.plugins.removeLast() }
        let admitted = Channel.onlyPeerDisplaysBecameReadable(before: [before], after: [after], protecting: [])
        #expect(change == "drawn" ? admitted : !admitted)
        #expect(!Channel.onlyPeerDisplaysBecameReadable(before: [before], after: [after], protecting: [owner]))
    }

    @Test("The caption of an undrawn output slot is no destination",
          arguments: [("output", true), ("Output", true), ("Output 3-4", false), ("Stereo Out", false), ("Bus 1", false)])
    func genericCaption(label: String, generic: Bool) {
        let read = Channel.isGenericOutputCaption(label)
        if generic { #expect(read) } else { #expect(!read) }
    }

    private static func replacement(of strip: AXUIElement, id: Int, in f: Fixture) -> AXUIElement {
        let b = f.builder, copy = b.element(id)
        b.setRole(copy, kAXLayoutItemRole as String)
        b.setAttribute(copy, kAXNumberOfCharactersAttribute as String, 0)
        b.setAttribute(copy, kAXInsertionPointLineNumberAttribute as String, 0)
        b.setChildren(copy, b.makeAXRuntime().children(strip))
        return copy
    }

    @Test("Strips are followed over a redraw by place, only while the names agree", arguments: ["same", "renamed", "fewer"])
    func censusFollowsARedraw(change: String) async throws {
        let f = try Fixture(withViewport: true)
        defer { f.removeBundle() }
        try await Self.owned {
            let held = try #require(Channel.HeldSelectionAssociation(window: f.window, logic: f.logic(),
                expectedProject: nil, requiresProjectReference: false))
            let rows = try #require(Channel.defaultGetMixerStates(runtime: f.logic(), stoppingWhen: { false }).states)
            let census = try #require(Channel.RoutingCensus(held, rows: rows))
            #expect(census.follow(f.strips))
            let next = Self.replacement(of: f.strips[0], id: 2_911_200, in: f)
            if change == "renamed" {
                let name = f.builder.makeAXRuntime().children(next)[0]
                f.builder.setAttribute(name, kAXValueAttribute as String, "Another")
            }
            let followed = census.follow(change == "fewer" ? [next] : [next, f.strips[1]])
            if change == "same" { #expect(followed) } else { #expect(!followed) }
            #expect(CFEqual(census.owners[0].strip, change == "same" ? next : f.strips[0]))
            #expect(CFEqual(census.owners[1].strip, f.strips[1]))
        }
    }

    /// The live redraw (12-28 13:44:40): cancelling a bus input's menu replaced the strips. Strip 2 is a
    /// return without a header.
    @Test("A return's input survives the redraw of its own menu, and a renamed peer refuses", arguments: ["same", "renamed"])
    func returnInputSurvivesItsMenu(change: String) async throws {
        let f = try Fixture(withViewport: true, extraMixerStrips: 1), b = f.builder
        defer { f.removeBundle() }
        let outer = b.element(2_911_300), input = b.element(2_911_301), root = b.element(2_911_302)
        let bus = b.element(2_911_303), menu = b.element(2_911_304), echo = b.element(2_911_305), leaf = b.element(2_911_306)
        b.setRole(outer, kAXGroupRole as String); b.setAttribute(outer, kAXDescriptionAttribute as String, "Mixer")
        b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
        b.setChildren(outer, [f.mixer])
        b.setChildren(f.window, [f.rail, outer, b.element(1_965_720), f.scroll])
        b.setButton(input, description: "Bus 1", help: "Input slot. Choose the channel strip input source.",
                    x: 0, y: 0, width: 60, height: 20)
        b.setChildren(input, []); b.setActionNames(input, [kAXPressAction as String])
        b.setChildren(f.strips[2], b.makeAXRuntime().children(f.strips[2]) + [input])
        for node in [root, menu] { b.setRole(node, kAXMenuRole as String) }
        for (node, title) in [(echo, "Bus 1 ← Audio 2"), (bus, "Bus"), (leaf, "Bus 1 ← Audio 2")] {
            b.setRole(node, kAXMenuItemRole as String); b.setAttribute(node, kAXTitleAttribute as String, title)
            b.setChildren(node, [])
        }
        for node in [echo, leaf] { b.setAttribute(node, "AXMenuItemMarkChar", "✓") }
        b.setChildren(menu, [leaf]); b.setChildren(bus, [menu]); b.setChildren(root, [echo, bus])
        b.setActionNames(root, [kAXCancelAction as String])
        let peer = Self.replacement(of: f.strips[0], id: 2_911_310, in: f)
        let receiver = Self.replacement(of: f.strips[2], id: 2_911_311, in: f)
        f.routingAction = { element, action in
            if CFEqual(element, input), action == kAXPressAction as String {
                f.inputMenuPresses += 1
                f.builder.setChildren(f.mixer, f.strips + [root]); return true
            }
            guard CFEqual(element, root), action == kAXCancelAction as String else {
                Issue.record("Only the input menu and its Cancel are allowed"); return false
            }
            f.inputMenuCancels += 1
            if change == "renamed" {
                f.builder.setAttribute(f.builder.makeAXRuntime().children(peer)[0], kAXValueAttribute as String, "Another")
            }
            f.routingOtherReplacement = peer
            f.builder.setChildren(f.mixer, [peer, f.strips[1], receiver])
            return true
        }
        let fresh = try await Self.inspect(f, domains: [.tracks, .strips, .associations, .routing])
        #expect(f.inputMenuPresses == 1 && f.inputMenuCancels == 1)
        if change == "same" {
            #expect(fresh.stable)
            #expect(fresh.checkedInputs.count == 1)
            let held = try #require(fresh.checkedInputs.first)
            #expect(CFEqual(held.receiver.strip, receiver))
            #expect(held.busNumber == 1)
            #expect(fresh.uncheckedRoutingMenus == 0)
            #expect(!fresh.selectionAssociations.contains { CFEqual($0.strip.strip, peer) || CFEqual($0.strip.strip, f.strips[0]) },
                    "Following a strip by place names no track for it")
        } else {
            #expect(!fresh.stable)
            #expect(fresh.checkedInputs.isEmpty)
        }
    }

    /// The live redraw (12-28 21:54, LB-209): an earlier menu made Logic draw the strips anew up to 0.6 s later,
    /// and the return was replaced under its own read before anything was chosen. Its new strip is read once more,
    /// and a second replacement is not followed by a third read.
    @Test("A return replaced under its read is read once more on its new strip, never a third time", arguments: [false, true])
    func replacedReturnIsReadOnceMore(replacedAgain: Bool) async throws {
        let f = try Fixture(withViewport: true, extraMixerStrips: 1), b = f.builder
        defer { f.removeBundle() }
        let outer = b.element(2_911_400), input = b.element(2_911_401), root = b.element(2_911_402)
        let bus = b.element(2_911_403), menu = b.element(2_911_404), echo = b.element(2_911_405), leaf = b.element(2_911_406)
        b.setRole(outer, kAXGroupRole as String); b.setAttribute(outer, kAXDescriptionAttribute as String, "Mixer")
        b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
        b.setChildren(outer, [f.mixer])
        b.setChildren(f.window, [f.rail, outer, b.element(1_965_720), f.scroll])
        b.setButton(input, description: "Bus 1", help: "Input slot. Choose the channel strip input source.",
                    x: 0, y: 0, width: 60, height: 20)
        b.setChildren(input, []); b.setActionNames(input, [kAXPressAction as String])
        b.setChildren(f.strips[2], b.makeAXRuntime().children(f.strips[2]) + [input])
        for node in [root, menu] { b.setRole(node, kAXMenuRole as String) }
        for (node, title) in [(echo, "Bus 1 ← Audio 2"), (bus, "Bus"), (leaf, "Bus 1 ← Audio 2")] {
            b.setRole(node, kAXMenuItemRole as String); b.setAttribute(node, kAXTitleAttribute as String, title)
            b.setChildren(node, [])
        }
        for node in [echo, leaf] { b.setAttribute(node, "AXMenuItemMarkChar", "✓") }
        b.setChildren(menu, [leaf]); b.setChildren(bus, [menu]); b.setChildren(root, [echo, bus])
        b.setActionNames(root, [kAXCancelAction as String])
        let first = Self.replacement(of: f.strips[2], id: 2_911_410, in: f)
        let second = Self.replacement(of: f.strips[2], id: 2_911_411, in: f)
        let returns = [f.strips[2], first, second]
        // Every read of the return, by the strip it reads. Each read checks the window list before its press.
        let reads = MutableBox<[AXUIElement]>([])
        f.routingWindowListRead = {
            guard let held = AXMixerStripBinding.current?.strip, returns.contains(where: { CFEqual($0, held) }),
                  !reads.value.contains(where: { CFEqual($0, held) }) else { return }
            reads.value.append(held)
            guard reads.value.count == 1 || (replacedAgain && reads.value.count == 2) else { return }
            f.builder.setChildren(f.mixer, [f.strips[0], f.strips[1], returns[reads.value.count]])
        }
        f.routingAction = { element, action in
            let shown = f.builder.makeAXRuntime().children(f.mixer).filter { !CFEqual($0, root) }
            if CFEqual(element, input), action == kAXPressAction as String {
                f.inputMenuPresses += 1
                f.builder.setChildren(f.mixer, shown + [root]); return true
            }
            guard CFEqual(element, root), action == kAXCancelAction as String else {
                Issue.record("Only the input menu and its Cancel are allowed"); return false
            }
            f.inputMenuCancels += 1
            f.builder.setChildren(f.mixer, shown)
            return true
        }
        let fresh = try await Self.inspect(f, domains: [.tracks, .strips, .associations, .routing])
        #expect(reads.value.count == 2, "One more read, never a third")
        if replacedAgain {
            #expect(f.inputMenuPresses == 0)
            #expect(fresh.checkedInputs.isEmpty)
            #expect(fresh.uncheckedRoutingMenus == 1)
        } else {
            #expect(f.inputMenuPresses == 1 && f.inputMenuCancels == 1)
            #expect(fresh.checkedInputs.count == 1)
            let held = try #require(fresh.checkedInputs.first)
            #expect(CFEqual(held.receiver.strip, first))
            #expect(held.busNumber == 1)
            #expect(fresh.uncheckedRoutingMenus == 0)
        }
    }
}
