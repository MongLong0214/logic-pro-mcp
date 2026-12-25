@preconcurrency import ApplicationServices
import Foundation
import Testing

@testable import LogicProMCP

/// #1516: views, zoom to fit and bounce in place act on Logic's own controls, not on a key the user bound.
@Suite("#1516 views, zoom and bounce in place without a key")
struct Issue1516ViewTests {
    /// The parts of a project window these commands touch, with Logic's behaviour as measured on 13.0.
    final class Window: @unchecked Sendable {
        let b: FakeAXRuntimeBuilder
        let app, window, bar, tracks, toolbar, scroll, content, across, down, hbar, vbar, automation, rail: AXUIElement
        var boxes: [AccessibilityChannel.MainWindowPane: AXUIElement] = [:]
        var tabNames = [AXLocalePolicy.pianoRollEditorTab.canonical, AXLocalePolicy.scoreEditorTab.canonical, "Smart Tempo"]
        var tab = 0
        var nextTab = 900
        var pressed: [AXUIElement] = []
        var answers = true
        let regions: [AXUIElement]
        /// Each region: bar it starts at, bars it lasts, track.
        let layout: [(CGFloat, CGFloat, CGFloat)]
        var zoom = (across: 0.2, down: 0.4), scrolled = (across: 0.0, down: 0.0)
        let editorPane, tabGroup: AXUIElement

        init(layout: [(CGFloat, CGFloat, CGFloat)] = [(0, 4, 0), (30, 4, 1)], selected: Set<Int> = []) {
            self.layout = layout
            let b = FakeAXRuntimeBuilder()
            self.b = b
            func e(_ id: Int, _ role: String, _ description: String? = nil) -> AXUIElement {
                let x = b.element(id); b.setAttribute(x, kAXRoleAttribute, role)
                if let description { b.setAttribute(x, kAXDescriptionAttribute, description) }
                return x
            }
            app = b.element(1); window = e(2, kAXWindowRole); bar = e(3, kAXGroupRole, "Control Bar")
            tracks = e(4, kAXGroupRole, "Tracks"); toolbar = e(5, kAXGroupRole); scroll = e(6, kAXScrollAreaRole)
            content = e(7, kAXGroupRole, "Tracks contents")
            across = e(8, kAXSliderRole, AXLocalePolicy.horizontalZoomSlider.canonical)
            down = e(9, kAXSliderRole, AXLocalePolicy.verticalZoomSlider.canonical)
            hbar = e(10, kAXScrollBarRole); vbar = e(11, kAXScrollBarRole); automation = e(12, kAXCheckBoxRole)
            rail = e(13, kAXGroupRole, "Tracks header"); editorPane = e(14, kAXGroupRole); tabGroup = e(15, kAXGroupRole)
            regions = layout.indices.map { i in
                let r = e(100 + i, kAXLayoutItemRole, "Region \(i)")
                return r
            }
            b.setAttribute(app, kAXMainWindowAttribute, window); b.setAttribute(app, kAXWindowsAttribute, [window])
            b.setAttribute(window, kAXModalAttribute, false)
            b.setAttribute(hbar, kAXOrientationAttribute, kAXHorizontalOrientationValue)
            b.setAttribute(vbar, kAXOrientationAttribute, kAXVerticalOrientationValue)
            b.setAttribute(automation, kAXSubroleAttribute, "AXSegment"); b.setAttribute(automation, kAXValueAttribute, 0)
            b.setAttribute(automation, kAXHelpAttribute, AXLocalePolicy.tracksAutomationButtonHelp.canonical + "   A")
            for (i, pane) in [AccessibilityChannel.MainWindowPane.library, .inspector, .mixer, .editors].enumerated() {
                let box = e(20 + i, kAXCheckBoxRole)
                b.setAttribute(box, kAXIdentifierAttribute, pane.rawValue); b.setAttribute(box, kAXValueAttribute, 0)
                boxes[pane] = box
            }
            b.setChildren(bar, [.library, .inspector, .mixer, .editors].map { boxes[$0]! })
            let headers = (0..<2).map { row -> AXUIElement in
                let h = e(30 + row, kAXLayoutItemRole), field = e(40 + row, kAXTextFieldRole, "Track \(row)")
                b.setChildren(h, [field]); place(h, CGRect(x: 0, y: 100 + CGFloat(row) * 40, width: 200, height: 40)); return h
            }
            b.setChildren(rail, headers); b.setChildren(toolbar, [automation, across, down])
            b.setChildren(scroll, [content, hbar, vbar]); b.setChildren(content, regions)
            b.setChildren(tracks, [toolbar, scroll]); b.setChildren(window, [bar, rail, tracks])
            for (i, r) in regions.enumerated() {
                b.setAttribute(r, kAXSelectedAttribute, selected.contains(i))
                b.setAttribute(r, kAXHelpAttribute, "Region starts at \(Int(layout[i].0) + 1) bars and ends at \(Int(layout[i].0 + layout[i].1) + 1) bars, MIDI region.")
            }
            place(window, CGRect(x: 0, y: 0, width: 1_400, height: 900)); place(scroll, CGRect(x: 200, y: 100, width: 1_017, height: 417))
            place(hbar, CGRect(x: 199, y: 500, width: 1_002, height: 17)); place(vbar, CGRect(x: 1_200, y: 99, width: 17, height: 402))
            arrange()
        }
        func place(_ e: AXUIElement, _ r: CGRect) {
            b.setAttribute(e, kAXPositionAttribute, axPoint(r.minX, r.minY)); b.setAttribute(e, kAXSizeAttribute, axSize(r.width, r.height))
        }
        /// Widths grow exponentially with the slider, as Logic's do.
        func arrange() {
            let perBar = CGFloat(2 * pow(2.0, zoom.across * 14)), perTrack = CGFloat(12 + zoom.down * 400)
            let whole = CGSize(width: max(1_000, perBar * 200 + 9), height: max(400, perTrack * 3))
            let origin = CGPoint(x: 200 - scrolled.across * (whole.width - 1_000), y: 100 - scrolled.down * (whole.height - 400))
            place(content, CGRect(origin: origin, size: whole))
            for (r, (start, length, track)) in zip(regions, layout) {
                place(r, CGRect(x: origin.x + 9 + start * perBar, y: origin.y + track * perTrack, width: length * perBar, height: perTrack - 2))
            }
            for (e, value) in [(across, zoom.across), (down, zoom.down), (hbar, scrolled.across), (vbar, scrolled.down)] { b.setAttribute(e, kAXValueAttribute, value) }
        }
        func editors() {
            let open = (b.attributeValue(boxes[.editors]!, kAXValueAttribute as String) as? NSNumber)?.boolValue == true
            b.setChildren(window, open ? [bar, rail, tracks, editorPane] : [bar, rail, tracks])
            let tabs = tabNames.enumerated().map { i, name -> AXUIElement in   // new elements each time, as Logic makes them
                nextTab += 1; let t = b.element(nextTab)
                b.setAttribute(t, kAXRoleAttribute, kAXRadioButtonRole); b.setAttribute(t, kAXDescriptionAttribute, name)
                b.setAttribute(t, kAXValueAttribute, i == tab ? 1 : 0); return t
            }
            b.setChildren(tabGroup, tabs); b.setChildren(editorPane, [tabGroup])
        }
        var runtime: AXLogicProElements.Runtime {
            b.makeLogicRuntime(appElement: app, setAttributeHandler: { [self] e, name, value in
                guard name == kAXValueAttribute as String, let number = (value as? NSNumber)?.doubleValue else { return true }
                if CFEqual(e, across) { zoom.across = number } else if CFEqual(e, down) { zoom.down = number }
                else if CFEqual(e, hbar) { scrolled.across = number } else if CFEqual(e, vbar) { scrolled.down = number }
                arrange(); return true
            }, performActionHandler: { [self] e, _ in
                pressed.append(e)
                if let names = b.attributeValue(e, kAXRoleAttribute as String) as? String, names == kAXRadioButtonRole as String,
                   let name = b.attributeValue(e, kAXDescriptionAttribute as String) as? String {
                    tab = tabNames.firstIndex(of: name) ?? tab; editors()
                } else if let old = b.attributeValue(e, kAXValueAttribute as String) as? NSNumber {
                    b.setAttribute(e, kAXValueAttribute, old.boolValue ? 0 : 1)
                    if CFEqual(e, boxes[.editors]!) { editors() }
                }
                return answers
            })
        }
        func toggle(_ operation: String) async -> [String: Any] {
            sharedJSONObject(await AccessibilityChannel.toggleView(operation, runtime: runtime).message) ?? [:]
        }
        func visible(_ i: Int) -> Bool {
            guard let origin = AXHelpers.getPosition(regions[i], runtime: runtime.ax), let size = AXHelpers.getSize(regions[i], runtime: runtime.ax) else { return false }
            return CGRect(x: 198, y: 98, width: 1_004, height: 404).contains(CGRect(origin: origin, size: size))
        }
    }

    /// Old: Library, Inspector and Mixer needed a letter key or a MIDI binding and answered State B unread.
    @Test("a pane is toggled by its control bar button and read back", arguments: ["view.toggle_library", "view.toggle_inspector", "view.toggle_mixer"])
    func panes(operation: String) async throws {
        let w = Window(); w.answers = false     // Logic answered one of these presses -25205 although it took
        for shown in [true, false] {
            let reply = await w.toggle(operation)
            #expect(reply["state"] as? String == "A")
            let visible = try #require(reply["visible"] as? Bool)
            #expect(visible == shown)
        }
        #expect(w.pressed.count == 2)
    }

    @Test func explicitLibraryVisibilityIsIdempotent() async {
        let w = Window()
        for visible in [true, true, false, false] {
            let result = await AccessibilityChannel.toggleView("view.toggle_library", runtime: w.runtime, visible: visible)
            do {
                let held = sharedJSONObject(result.message)?["visible"] as? Bool == visible
                #expect(held)
            }
        }
        #expect(w.pressed.count == 2)
    }

    @Test("a pane whose button is not in the control bar is refused and nothing is pressed")
    func customizedBar() async throws {
        let w = Window(); w.b.setChildren(w.bar, [])
        let reply = await w.toggle("view.toggle_library")
        #expect(reply["state"] as? String == "C")
        #expect(w.pressed.isEmpty)
    }

    @Test("an editor is opened on its tab, changed to the other, and closed by its own command")
    func editorTabs() async throws {
        let w = Window(); w.editors()
        #expect(await w.toggle("view.toggle_score_editor")["state"] as? String == "A")
        #expect(w.tab == 1)
        #expect(await w.toggle("view.toggle_piano_roll")["state"] as? String == "A")
        #expect(w.tab == 0)
        let closed = await w.toggle("view.toggle_piano_roll")
        #expect(closed["state"] as? String == "A")
        let visible = try #require(closed["visible"] as? Bool)
        #expect(!visible)
        let editorsAreOn = try #require(AccessibilityChannel.isOn(w.boxes[.editors]!, runtime: w.runtime))
        #expect(!editorsAreOn)
    }

    /// With an audio track selected the pane has no such tab (measured).
    @Test("without the tab the editor pane is closed again and the reply says why")
    func noTab() async throws {
        let w = Window(); w.tabNames = []; w.editors()
        let reply = await w.toggle("view.toggle_piano_roll")
        #expect(reply["state"] as? String == "C")
        let restored = try #require(reply["editors_restored"] as? Bool)
        #expect(restored)
        let editorsAreOn = try #require(AccessibilityChannel.isOn(w.boxes[.editors]!, runtime: w.runtime))
        #expect(!editorsAreOn)
    }

    @Test("automation is toggled by the Tracks toolbar's own button")
    func automation() async throws {
        let w = Window()
        #expect(await w.toggle("automation.toggle_view")["state"] as? String == "A")
        #expect(w.pressed.count == 1 && CFEqual(w.pressed[0], w.automation))
    }

    @Test("zoom to fit shows all regions when none is selected, and fills the area with the selected one otherwise")
    func zoomToFit() async throws {
        let all = Window()
        let reply = try #require(sharedJSONObject(await AccessibilityChannel.zoomToFit(runtime: all.runtime).message))
        #expect(reply["state"] as? String == "A")
        #expect(reply["scope"] as? String == "all_regions")
        #expect(all.visible(0) && all.visible(1))
        let one = Window(selected: [1])
        let second = try #require(sharedJSONObject(await AccessibilityChannel.zoomToFit(runtime: one.runtime).message))
        #expect(second["state"] as? String == "A")
        #expect(second["scope"] as? String == "selected_regions")
        #expect(one.visible(1) && !one.visible(0))
        #expect(one.zoom.across > all.zoom.across)
        #expect(all.pressed.isEmpty && one.pressed.isEmpty)
    }

    @Test("zoom to fit without a region changes nothing")
    func nothingToFit() async throws {
        let w = Window(layout: [])
        let reply = try #require(sharedJSONObject(await AccessibilityChannel.zoomToFit(runtime: w.runtime).message))
        #expect(reply["state"] as? String == "C")
        #expect(w.zoom.across == 0.2 && w.zoom.down == 0.4)
    }

    /// The operations a public command reaches: none may need a MIDI or key binding (#1516).
    @Test("no public view, zoom, bounce or pause route needs a binding or a key", arguments: [
        "transport.pause", "transport.resume", "transport.rewind", "transport.fast_forward", "nav.zoom_to_fit",
        "edit.bounce_in_place", "edit.normalize", "view.toggle_mixer", "view.toggle_piano_roll", "view.toggle_score_editor",
        "view.toggle_step_editor", "view.toggle_library", "view.toggle_inspector", "automation.toggle_view",
    ])
    func noKeyRoute(operation: String) throws {
        let route = try #require(ChannelRouter.v2RoutingTable[operation])
        #expect(!route.isEmpty)
        #expect(!route.contains(.midiKeyCommands) && !route.contains(.cgEvent))
    }

    /// SHIFT goes down before PLAY and up after it, so it is never left held.
    @Test("pause is SHIFT and PLAY on the Mackie surface")
    func pauseBytes() async {
        let transport = MockMCUTransport()
        let channel = MCUChannel(transport: transport, cache: StateCache())
        _ = await channel.execute(operation: "transport.pause", params: [:])
        #expect(await transport.sentBytes.flatMap { $0 } == [0x90, 0x46, 0x7F, 0x90, 0x5E, 0x7F, 0x90, 0x5E, 0x00, 0x90, 0x46, 0x00])
    }

    /// The control bar's position display: a write moves one step toward the value, as measured on 13.0.
    final class Position: @unchecked Sendable {
        let b: FakeAXRuntimeBuilder
        let app, window, bar, group, barSlider, beatSlider, play: AXUIElement
        var at: (bar: Int, beat: Int)
        var writes = 0
        var stuck = false
        var early = false
        init(_ bar: Int, _ beat: Int, playing: Bool = false) {
            at = (bar, beat)
            let b = FakeAXRuntimeBuilder()
            self.b = b
            func e(_ id: Int, _ role: String, _ description: String) -> AXUIElement {
                let x = b.element(id); b.setAttribute(x, kAXRoleAttribute, role); b.setAttribute(x, kAXDescriptionAttribute, description); return x
            }
            app = b.element(1); window = e(2, kAXWindowRole, ""); self.bar = e(3, kAXGroupRole, "Control Bar")
            group = e(4, kAXGroupRole, AXLocalePolicy.playheadPositionGroupLabel.canonical)
            barSlider = e(5, kAXSliderRole, AXLocalePolicy.barSliderLabel.canonical)
            beatSlider = e(6, kAXSliderRole, AXLocalePolicy.beatSliderLabel.canonical)
            play = e(7, kAXCheckBoxRole, AXLocalePolicy.transportPlayControl.canonical)
            b.setAttribute(app, kAXMainWindowAttribute, window); b.setAttribute(app, kAXWindowsAttribute, [window])
            b.setAttribute(play, kAXValueAttribute, playing ? 1 : 0)
            b.setChildren(window, [self.bar]); b.setChildren(self.bar, [group, play]); b.setChildren(group, [barSlider, beatSlider]); show()
        }
        func show() { b.setAttribute(barSlider, kAXValueAttribute, at.bar); b.setAttribute(beatSlider, kAXValueAttribute, at.beat) }
        func step(forward: Bool) async -> [String: Any] {
            let runtime = b.makeLogicRuntime(appElement: app, setAttributeHandler: { [self] e, _, value in
                writes += 1
                let wanted = (value as? NSNumber)?.intValue ?? 0
                if !stuck {
                    if early { at = (wanted - 1, 4) }
                    else if CFEqual(e, barSlider) { at.bar += (wanted - at.bar).signum() }
                    else { at.beat += (wanted - at.beat).signum() }
                    show()
                }
                return true
            }, performActionHandler: nil)
            return sharedJSONObject(await AccessibilityChannel.stepOneBar(forward: forward, runtime: runtime).message) ?? [:]
        }
    }

    /// Where Logic's own Rewind and Forward keys went from the same places (measured).
    @Test("one bar back and forward land where Logic's own commands do", arguments: [
        (5, 1, false, 4), (5, 1, true, 6), (5, 3, false, 5), (5, 3, true, 6),
    ])
    func oneBar(bar: Int, beat: Int, forward: Bool, lands: Int) async throws {
        let p = Position(bar, beat)
        #expect(await p.step(forward: forward)["state"] as? String == "A")
        #expect(p.at.bar == lands && p.at.beat == 1)
    }

    @Test("rewind at bar 1 changes nothing, and a playing transport keeps its beat")
    func edges() async throws {
        let first = Position(1, 1)
        let reply = await first.step(forward: false)
        let unchanged = try #require(reply["unchanged"] as? Bool)
        #expect(unchanged && first.writes == 0)
        let running = Position(9, 3, playing: true)
        #expect(await running.step(forward: false)["state"] as? String == "A")
        #expect(running.at.bar == 8 && running.at.beat == 3)
    }

    @Test(arguments: [true, false]) func previousBeatIsNotTheBarStart(_ forward: Bool) async {
        let p = Position(9, 1)
        p.early = true
        let result = await p.step(forward: forward)
        #expect(result["state"] as? String == "B")
        #expect(result["observed"] as? String == (forward ? "9.4" : "7.4"))
    }

    @Test func rewindCannotVerifyTheOriginalBarWhenThePlayheadIsRunning() async {
        let p = Position(9, 3, playing: true)
        p.stuck = true
        #expect(await p.step(forward: false)["state"] as? String == "B")
    }

    @Test("a playhead that did not move is not reported as moved")
    func stuckPlayhead() async {
        let p = Position(5, 1); p.stuck = true
        #expect(await p.step(forward: true)["state"] as? String == "B")
    }

}

/// #1697: the table is text inside the program, so a row that does not decode would stop the server at first use.
@Suite("#1697 recipe table")
struct Issue1697RecipeTableTests {
    @Test("every row decodes, names an operation and a known state")
    func rows() {
        #expect(QualificationRecipes.table.recipes.count > 50)
        for row in QualificationRecipes.table.recipes {
            #expect(OperationID(rawValue: row.op) != nil, "\(row.op)")
            if let state = row.state { #expect(QualificationRecipes.table.states[state] != nil, "\(row.op): \(state)") }
        }
    }

    @Test("the gate runs the rows whose readings the server gives, and only those")
    func gateRows() throws {
        #expect(!QualificationRecipes.provedByRunner(.tracksSelect))
        #expect(QualificationTransport.mutationRestorePolicy(for: .tracksSelect) == .trackSelection)
        #expect(!QualificationRecipes.provedByRunner(.editRedo))
        for id in [OperationID.editSplit, .editDuplicate, .editBounceInPlace, .tracksDuplicate, .tracksCreateAudio] {
            let policy = try #require(QualificationTransport.mutationRestorePolicy(for: id), "\(id.rawValue)")
            #expect(policy.isValid, "\(id.rawValue)")
            #expect(QualificationRecipes.gateRow(for: id) != nil, "\(id.rawValue)")
        }
        #expect(QualificationRecipes.gateRow(for: .editCopy) == nil)         // the clipboard is read outside the server
        #expect(QualificationRecipes.gateRow(for: .midiSendNote) == nil)
    }

    @Test("a reading must move the way the row says")
    func expectations() {
        func holds(_ expect: [String: QualificationRecipe.Value], _ before: [String], _ after: [String]) -> Bool {
            QualificationRecipes.holds(expect, before: before, after: after) { $0 }
        }
        #expect(holds(["delta": .number(1)], ["a"], ["a", "b"]))
        #expect(!holds(["delta": .number(1)], ["a"], ["a"]))
        #expect(!holds(["delta": .number(-1), "removes": .list([.text("a")])], ["a", "b"], ["a"]))
        #expect(holds(["adds": .list([.text("x")])], ["a"], ["x"]))
        #expect(!holds(["unknown": .bool(true)], ["a"], ["b"]))
    }

    @Test("a record is credited only when the reading moved and came back")
    func record() {
        func raw(_ names: [String]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: ["data": names.enumerated().map {
                ["name": $0.element, "trackIndex": 0, "startBar": $0.offset + 1, "endBar": $0.offset + 2] as [String: Any]
            }]), as: UTF8.self)
        }
        func record(_ after: [String], _ restored: [String]) -> Bool {
            QualificationMutationRestoreRecord(operationID: "edit.split", preState: raw(["a"]), mutation: #"{"state":"A"}"#,
                readback: raw(after), restore: #"{"state":"A"}"#, restoreReadback: raw(restored)).verifiedCycleShape
        }
        #expect(record(["a", "b"], ["a"]))
        #expect(!record(["a"], ["a"]))
        #expect(!record(["a", "b"], ["a", "b"]))
    }
}
