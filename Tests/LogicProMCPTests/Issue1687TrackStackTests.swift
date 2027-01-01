@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1687 track stacks, against a fake Logic that behaves as Logic 13.0 (7801) was measured to
/// (ko-KR, 2026-12-08, bugs/1687 m1..m4): stack members are not marked on their headers, the
/// Mixer's Track Stack switch collapses and expands a stack, Create Track Stack… stacks the
/// selection where its first track was (folder collapsed, summing expanded) and selects the new
/// main track with its members, and Flatten Stack puts the members back at the stack's level.
@Suite struct Issue1687TrackStackTests {
    /// Header control counts measured on Logic 13.0: ordinary and summing headers carry
    /// mute, solo, record, input monitoring (4 checkboxes) plus pan and volume (2 sliders); a
    /// folder header carries mute and solo and volume only.
    static let ordinary = (4, 2), folderControls = (2, 1)

    final class FakeLogic: TrackStackSurface, @unchecked Sendable {   // driven from one task at a time
        final class Node {
            var name: String
            var kind: TrackStackKind?
            var collapsed = false
            var children: [Node] = []
            weak var parent: Node?
            var muted = false
            var bus = 1
            init(_ name: String, kind: TrackStackKind? = nil) { self.name = name; self.kind = kind }
        }
        let root = Node("root")
        let folders = TrackFolderReceipts()
        let ax = FakeAXRuntimeBuilder()
        var ids: [ObjectIdentifier: Int] = [:]
        var document: String? = "fixture"
        var complete = true
        var failMixerOnce = false
        var onRoutes: ((FakeLogic) -> Void)?
        func populationFailure(_ rows: [TrackStackRow]) -> TrackStackEngine.Failure? {
            complete ? nil : .hiddenTracksUnreadable
        }
        var selected: Set<ObjectIdentifier> = []
        var sheet: TrackStackKind?? = nil   // .some(nil) open, nothing chosen
        var stackCounter = 0
        var createdName: String?
        var redrawOnRestore = false
        var toggles = 0
        var failToggleOnRestore = false
        var createButtonWorks = true
        var createLeavesTheSheet = false // Create was pressed and nothing happened (#1991)
        var mixerSelects = true
        var afterSelection: ((FakeLogic) -> Void)?
        var afterFlatten: ((FakeLogic) -> Void)?
        var unknownHeader: String?       // this row's stack-header status does not read
        var unreadMute: String?          // this row's mute does not read
        var refuseToggleOf: String?      // the Mixer switch of this stack is not found
        var cancelAfterSelect = false    // the request task is cancelled while the selection moves
        var cancelAfterOpen = false      // the request task is cancelled right after a stack opens
        var zeroControls: String?        // this stack header exposes no channel controls
        var unreadControls: String?      // a child role of this row does not read
        var noEffectOnce: String?        // the first press of this stack's switch does nothing
        var playing = false
        func stopped() -> Bool { !playing }
        var log: [String] = []

        init(_ names: [String]) {
            for name in names { add(Node(name), to: root) }
        }
        func add(_ node: Node, to parent: Node, at: Int? = nil) {
            node.parent = parent
            if let at { parent.children.insert(node, at: at) } else { parent.children.append(node) }
        }
        var visible: [Node] {
            var out: [Node] = []
            func walk(_ n: Node) { for c in n.children { out.append(c); if c.kind != nil, !c.collapsed { walk(c) } } }
            walk(root); return out
        }
        func node(_ name: String) -> Node? {
            func walk(_ n: Node) -> Node? { for c in n.children { if c.name == name { return c }; if let f = walk(c) { return f } }; return nil }
            return walk(root)
        }

        func rows() -> [TrackStackRow]? {
            visible.map { n in
                let controls = n.name == zeroControls ? (0, 0)
                    : n.kind == .folder ? Issue1687TrackStackTests.folderControls : Issue1687TrackStackTests.ordinary
                var row = TrackStackRow(name: n.name, isStackHeader: n.name == unknownHeader ? nil : n.kind != nil, collapsed: n.kind == nil ? nil : n.collapsed,
                                     checkBoxes: controls.0, sliders: controls.1,
                                     selected: selected.contains(ObjectIdentifier(n)), muted: n.name == unreadMute ? nil : n.muted)
                let key = ObjectIdentifier(n)
                if ids[key] == nil { ids[key] = ids.count + 2 }
                row.binding = .init(window: ax.element(1), document: document, header: ax.element(ids[key]!))
                if n.kind == .folder { row.pan = nil }
                row.controlsReadable = n.name != unreadControls
                return row
            }
        }
        var unreadableRoutes = false
        var rebuild = false
        var missingFolderStrip = false
        var missingOutput = false
        var withSend = false
        var misrouteAfterCreate = false
        var differentOutput = false
        func routes(for rail: [TrackStackRow], range: Range<Int>) -> [AuxBus.Strip]? {
            onRoutes?(self)
            guard !unreadableRoutes, visible.count == rail.count else { return nil }
            return visible[range].map { node in
                if node.kind == .folder {
                    if missingFolderStrip { return AuxBus.Strip(name: nil, input: .unreadable, output: .unreadable, sends: nil) }
                    return AuxBus.Strip(name: node.name, input: .noSlot, output: .noSlot, sends: [])
                }
                var parent = node.parent
                while parent?.kind == .folder { parent = parent?.parent }
                let output = parent?.kind == .summing ? "Bus \(parent?.bus ?? 0)" : "Stereo Output"
                let changed = (differentOutput || (misrouteAfterCreate && stackCounter > 0)) && node.name == "A"
                let send = SendSlotObservation(ordinal: 1, state: .occupiedUnknownDestination, levelRaw: 0,
                                               levelDescription: "-∞", bypassed: false, destinationDisplay: "Bus 8")
                return AuxBus.Strip(name: node.name, input: node.kind == .summing ? .source("Bus \(node.bus)") : .noSlot,
                                    output: missingOutput && node.name == "A" ? .unreadable : .destination(changed ? "Bus 27" : output),
                                    sends: withSend && node.name == "A" ? [send] : [])
            }
        }

        var staleStripNames: Set<String> = []
        func toggleDisclosure(row: Int, restoring original: [TrackStackRow]?) -> Bool {
            let restoring = original != nil
            guard let rail = rows() else { return false }
            for index in rail.indices where staleStripNames.contains(rail[index].name) {
                guard AXTrackStackSurface.permitsStripNameMismatch(
                    rows: rail, index: index, disclosure: row, restoring: original,
                    onlySelectedStrip: { false }) else { return false }
            }
            let v = visible
            guard v.indices.contains(row), v[row].kind != nil, v[row].name != refuseToggleOf else { return false }
            // The production seam decides whether a new (non-restoring) press may start.
            guard restoring || AXTrackStackSurface.actuate({ true }) else { return false }
            toggles += 1
            if v[row].name == noEffectOnce { noEffectOnce = nil; return true }
            if cancelAfterOpen, !restoring, v[row].collapsed { withUnsafeCurrentTask { $0?.cancel() } }
            if failToggleOnRestore, toggles % 2 == 0 { return true }   // acknowledged, no effect
            if restoring && redrawOnRestore { ids = ids.mapValues { $0 + 100 } }
            v[row].collapsed.toggle(); return true
        }
        func select(rows: [Int]) -> Bool {
            guard mixerSelects, AXTrackStackSurface.actuate({ true }) else { return false }
            let v = visible
            selected = Set(rows.map { ObjectIdentifier(v[$0]) })
            afterSelection?(self)
            if failMixerOnce { failMixerOnce = false; return false }
            if cancelAfterSelect { withUnsafeCurrentTask { $0?.cancel() } }
            return true
        }
        func pressCreateTrackStack() -> Bool {
            guard AXTrackStackSurface.actuate({ true }) else { return false }
            guard !selected.isEmpty else { return false }
            sheet = .some(nil); log.append("create-menu"); return true
        }
        func chooseInSheet(_ kind: TrackStackKind) -> Bool { guard sheet != nil else { return false }; sheet = .some(kind); return true }
        func pressSheetCreate() -> Bool {
            if createLeavesTheSheet { return true }
            guard createButtonWorks, case .some(.some(let kind)) = sheet else { return false }
            sheet = nil
            let chosen = visible.filter { selected.contains(ObjectIdentifier($0)) }
            guard let first = chosen.first, let parent = first.parent, let at = parent.children.firstIndex(where: { $0 === first }) else { return false }
            stackCounter += 1
            if rebuild { ids = ids.mapValues { $0 + 100 } }
            let header = Node(createdName ?? (kind == .folder ? "Sub \(stackCounter)" : "Sum \(stackCounter)"), kind: kind)
            header.bus = stackCounter
            header.collapsed = kind == .folder
            for n in chosen { n.parent?.children.removeAll { $0 === n } }
            add(header, to: parent, at: min(at, parent.children.count))
            for n in chosen { add(n, to: header) }
            selected = Set([ObjectIdentifier(header)] + chosen.map(ObjectIdentifier.init))
            log.append("created \(kind.rawValue)")
            return true
        }
        func pressSheetCancel() -> Bool { sheet = nil; log.append("cancel"); return true }
        func sheetIsOpen() -> Bool { sheet != nil }
        func pressFlattenStack() -> Bool {
            let chosen = visible.filter { selected.contains(ObjectIdentifier($0)) }
            guard chosen.count == 1, let header = chosen.first, header.kind != nil, let parent = header.parent,
                  let at = parent.children.firstIndex(where: { $0 === header }) else { return false }
            parent.children.remove(at: at)
            for (offset, child) in header.children.enumerated() { add(child, to: parent, at: at + offset) }
            afterFlatten?(self)
            log.append("flattened \(header.name)")
            return true
        }
        var onMuteWait: ((FakeLogic) -> Void)?
        func wait(_ seconds: Double, until check: () -> Bool) -> Bool {
            if seconds == 1 { onMuteWait?(self) }
            return check()
        }
    }

    static func json(_ result: ChannelResult) -> [String: Any] {
        let text: String
        switch result { case .success(let t), .error(let t), .notSent(let t): text = t }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    // MARK: Kind

    @Test("kind: summing carries channel controls, folder does not, and with no reference it is unreadable")
    func kindRule() throws {
        let ordinary = TrackStackRow(name: "A", isStackHeader: false)
        let summing = TrackStackRow(name: "S", isStackHeader: true, checkBoxes: 4, sliders: 2)
        let folder = TrackStackRow(name: "F", isStackHeader: true, checkBoxes: 2, sliders: 1)
        #expect(TrackStackEngine.kind(of: summing, among: [ordinary, summing]) == .summing)
        #expect(TrackStackEngine.kind(of: folder, among: [ordinary, folder]) == .folder)
        #expect(TrackStackEngine.kind(of: ordinary, among: [ordinary]) == nil)
        // Header configuration hides record, monitoring and pan everywhere: not readable.
        let bare = TrackStackRow(name: "B", isStackHeader: false, checkBoxes: 2, sliders: 1)
        #expect(TrackStackEngine.kind(of: folder, among: [bare, folder]) == nil)
    }

    // MARK: Read

    @Test("read: members of an expanded and of a collapsed nested stack, disclosure restored")
    func readNested() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let inner = FakeLogic.Node("Sum 9", kind: .summing)
        let outer = FakeLogic.Node("Sub 9", kind: .folder)
        let b = logic.node("B")!, c = logic.node("C")!
        logic.root.children.removeAll { $0 === b || $0 === c }
        logic.add(outer, to: logic.root, at: 1)
        logic.add(inner, to: outer)
        logic.add(b, to: inner); logic.add(c, to: inner)
        inner.collapsed = true                          // nested and collapsed
        let before = logic.rows()!.map(\.name)
        #expect(before == ["A", "Sub 9", "Sum 9", "D"])
        let structure = try TrackStackEngine.readStructure(logic).get()
        #expect(structure.entries.map(\.row.name) == ["A", "Sub 9", "Sum 9", "B", "C", "D"])
        #expect(structure.entries.map(\.depth) == [0, 0, 1, 2, 2, 0])
        #expect(structure.entries.map(\.visibleIndex) == [0, 1, 2, nil, nil, 3])
        let outerNode = try #require(structure.stack(atVisible: 1))
        #expect(outerNode.kind == .folder)
        #expect(outerNode.members.map { structure.entries[$0].row.name } == ["Sum 9"])
        let innerNode = try #require(structure.stack(atVisible: 2))
        #expect(innerNode.kind == .summing)
        #expect(try #require(innerNode.collapsed))
        #expect(innerNode.members.map { structure.entries[$0].row.name } == ["B", "C"])
        #expect(logic.rows()!.map(\.name) == before)
        #expect(inner.collapsed)
        #expect(!outer.collapsed)
    }

    @Test("read: a disclosure that does not come back fails the read and reports the residual rail")
    func readRestoreFailure() throws {
        let logic = FakeLogic(["A"])
        let s = FakeLogic.Node("Sub 1", kind: .folder)
        logic.add(s, to: logic.root); logic.add(FakeLogic.Node("M"), to: s)
        logic.failToggleOnRestore = true
        let result = TrackStackEngine.read(logic)
        let body = Self.json(result)
        #expect(!result.isSuccess)
        #expect(body["reason"] as? String == "stack_disclosure_not_restored")
        #expect(body["residual_state"] != nil)
    }

    // MARK: Create

    @Test func relationshipScope() throws {
        let logic = FakeLogic(["A", "B", "C"])
        let creation = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        #expect(logic.visible.map(\.name) == ["Sub 1", "C"])
        let removal = TrackStackEngine.flatten(logic, index: 0)
        for result in [creation, removal] {
            let body = Self.json(result)
            let preserved = try #require(body["preservation_verified"] as? Bool)
            #expect(!preserved)
            let missing = try #require(body["unverified_relationships"] as? [String])
            #expect(missing.contains("sidechains") && missing.contains("automation"))
            #expect(missing.contains(where: { $0.contains("A:") && $0.contains("collapsed") }))
        }
    }

    @Test func summingInspectionReportsBothLoans() throws {
        var restoration = AccessibilityChannel.StackRestoration()
        restoration.record(.error(#"{"mixer_view_restored":false,"selection_restored":true}"#))
        let refusal = Self.json(restoration.reporting(.error("{}")))
        let view = try #require(refusal["mixer_view_restored"] as? Bool)
        let selection = try #require(refusal["selection_restored"] as? Bool)
        #expect(!view)
        #expect(selection)
        restoration.record(.success(#"{"mixer_view_restored":true,"selection_restored":false}"#))
        let success = Self.json(restoration.reporting(.success("{}")))
        let finalView = try #require(success["mixer_view_restored"] as? Bool)
        let finalSelection = try #require(success["selection_restored"] as? Bool)
        #expect(!finalView)
        #expect(!finalSelection)
    }

    @Test func summingTargetChangedDuringInspection() throws {
        let logic = FakeLogic(["A", "B", "C"])
        let held = try #require(logic.rows())
        let old = logic.root.children.removeFirst()
        logic.add(FakeLogic.Node(old.name), to: logic.root, at: 0)
        let result = TrackStackEngine.create(logic, kind: .summing, indices: [0, 1], held: held)
        #expect(!result.isSuccess)
        #expect(logic.log.isEmpty && logic.selected.isEmpty)
    }

    private func wideMixer(_ middle: AXLogicProElements.InputSlotReading) -> [AuxBus.Strip] {
        (0..<62).map { i in
            AuxBus.Strip(name: "Strip \(i)", input: (15..<47).contains(i) ? middle : .source("Input 1"),
                         output: .destination("Stereo Output"), sends: [])
        }
    }

    @Test func middleSummingMembersNeedOnlyTheirCommonOutput() {
        let before = wideMixer(.unreadable)
        let names = ["Strip 30", "Strip 31"]
        #expect(before[30].unknown == ["input"])
        #expect(AccessibilityChannel.commonStackOutput(names: names, routes: before) != nil)
        var after = before
        for i in 30...31 { after[i].output = .destination("Bus 7") }
        after.insert(.init(name: "Sum", input: .source("Bus 7"), output: before[30].output, sends: []), at: 30)
        #expect(AccessibilityChannel.stackReceiver(before: before, after: after, bus: 7, name: "Sum", sources: names) == 30)
        after[1].output = .destination("Bus 8")
        #expect(AccessibilityChannel.stackReceiver(before: before, after: after, bus: 7, name: "Sum", sources: names) == nil)
        var body: [String: Any] = [:]
        AuxBus.reportUnverified(AuxBus.unverified(before), into: &body)
        #expect(body["unverified_strip_count"] as? Int == 32)
        #expect(body["unverified_strips"] as? [String] == (15..<25).map { "Strip \($0)" })
    }

    @Test func missingOrDifferentMemberOutputStopsBeforeSelection() {
        var routes = wideMixer(.unreadable)
        let names = ["Strip 30", "Strip 31"]
        routes[30].output = .unreadable
        #expect(AccessibilityChannel.commonStackOutput(names: names, routes: routes) == nil)
        routes[30].output = .destination("Bus 8")
        #expect(AccessibilityChannel.commonStackOutput(names: names, routes: routes) == nil)
        let logic = FakeLogic(["A", "B"])
        logic.missingOutput = true
        #expect(!TrackStackEngine.create(logic, kind: .summing, indices: [0, 1]).isSuccess)
        #expect(logic.log.isEmpty && logic.selected.isEmpty)
    }

    @Test func wideAllocationNeedsEveryPossibleInput() {
        var routes = wideMixer(.noSlot)
        for i in 15..<47 { routes[i].output = .unreadable }
        #expect(AuxBus.allocationReadable(routes, source: 0))
        #expect(AuxBus.free(in: routes, offered: [(7, "Bus 7")]) == 7)
        var after = routes
        after[0].output = .destination("Bus 7")
        after.append(.init(name: "Aux", input: .source("Bus 7"), output: .destination("Stereo Output"), sends: []))
        #expect(AuxBus.landed(before: routes, now: after, source: 0, via: .output, bus: 7, mayCreate: true)?.created == 62)
        routes[30] = wideMixer(.unreadable)[30]
        #expect(!AuxBus.allocationReadable(routes, source: 0))
        #expect(AuxBus.free(in: routes, offered: [(7, "Bus 7")]) == nil)
    }

    @Test func middleBanksCoverTheGapBetweenTwoDrawnEnds() {
        let frames = (0..<62).map { CGRect(x: $0 * 73, y: 0, width: 73, height: 500) }
        let stops = AccessibilityChannel.HeldSelectionAssociation.middleStops(
            frames: frames, width: 15 * 73, missing: Array(15..<47))
        #expect(stops == [15.0 / 47, 30.0 / 47, 45.0 / 47])
    }

    @Test func summingChecksMixerOnlyReceiver() {
        let source = AuxBus.Strip(name: "A", input: .noSlot, output: .destination("Stereo Output"), sends: [])
        let changed = AuxBus.Strip(name: "A", input: .noSlot, output: .destination("Bus 1"), sends: [])
        let aux = AuxBus.Strip(name: "Sum", input: .source("Bus 1"), output: .destination("Stereo Output"), sends: [])
        let other = AuxBus.Strip(name: "Other", input: .source("Bus 1"), output: .destination("Stereo Output"), sends: [])
        #expect(AccessibilityChannel.stackReceiver(before: [source], after: [aux, changed],
                                                    bus: 1, name: "Sum", sources: ["A"]) == 0)
        let collision = AccessibilityChannel.receiverChecks(before: [source, other], after: [aux, changed, other],
                                                             bus: 1, name: "Sum", sources: ["A"])
        #expect(collision.failed.contains(where: { $0["row"] == "Other" }))
        #expect(AccessibilityChannel.stackReceiver(before: [source, other], after: [aux, changed, other],
                                                    bus: 1, name: "Sum", sources: ["A"]) == nil)
    }

    @Test func selectionLeftByCreateGoesBackToTheTrackThatHadIt() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        #expect(logic.select(rows: [3]))
        let original = try #require(logic.outline())
        #expect(TrackStackEngine.create(logic, kind: .summing, indices: [1, 2]).isSuccess)
        #expect(logic.select(rows: [1, 2, 3]))
        TrackStackEngine.returnSelection(logic, from: original, header: 1, members: 2)
        #expect(logic.rows()?.map(\.selected) == [false, false, false, false, true])
        // A track selected outside the new stack is the user's own choice.
        #expect(logic.select(rows: [0]))
        TrackStackEngine.returnSelection(logic, from: original, header: 1, members: 2)
        #expect(logic.rows()?.map(\.selected) == [true, false, false, false, false])
    }

    @Test func selectionTimeoutRestoresOriginal() {
        let logic = FakeLogic(["A", "B", "C"])
        _ = logic.select(rows: [2])
        let original = logic.selected
        logic.failMixerOnce = true
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]))
        #expect(body["reason"] as? String == "selection_not_exact")
        #expect(logic.selected == original && logic.log.isEmpty)
    }

    // The 13.0 rail snapshots redact the names. The adjacent legend's
    // controls are from the en-US/ko-KR navigation-free censuses (2026-09-05).
    @Test(arguments: ["en", "ko"], ["absent", "shown", "hidden", "unknown", "failed", "missingGlobal"])
    func stackLegend(locale: String, state: String) throws {
        let url = Issue290SnapshotRedactionTests.fixtureURL("logic-13.0-desktop-\(locale)-track-headers.json")
        let capture = try JSONDecoder().decode(AXSnapshot.Document.self, from: Data(contentsOf: url))
        let names = capture.root.children.indices.map { "Track \($0)" }
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0, withMixer: false)
        let b = f.b
        let ko = locale == "ko"
        b.setRole(f.rail, capture.root.role)
        b.setAttribute(f.rail, kAXDescriptionAttribute, ko ? "트랙 헤더" : "Track Headers")
        for (header, node) in zip(f.rows, capture.root.children) { b.setRole(header, node.role) }
        func element(_ id: Int, _ role: String, _ description: String = "") -> AXUIElement {
            let e = b.element(id)
            b.setRole(e, role)
            b.setAttribute(e, kAXDescriptionAttribute, description)
            b.setAttribute(e, kAXWindowAttribute, f.window)
            return e
        }
        let split = element(701, "AXSplitGroup"), headerSplit = element(702, "AXSplitGroup")
        let scroll = element(703, "AXScrollArea"), legendSplit = element(704, "AXSplitGroup")
        let group = element(705, "AXGroup", ko ? "트랙 범례" : "Tracks legend")
        let bar = element(711, "AXGroup", "Control Bar")
        let transport = [element(712, "AXCheckBox", AXLocalePolicy.transportPlayControl.canonical),
                         element(713, "AXCheckBox", AXLocalePolicy.transportRecordControl.canonical)]
        for box in transport { b.setAttribute(box, kAXValueAttribute, 0) }
        b.setChildren(bar, transport)
        b.setChildren(f.window, [split, bar])
        b.setChildren(split, [legendSplit, headerSplit])
        b.setChildren(headerSplit, [scroll])
        b.setChildren(scroll, [f.rail])
        b.setChildren(legendSplit, [group])
        var controls = [element(706, "AXButton", ko ? "트랙 추가   ⌥⌘N" : "Add Tracks   ⌥⌘N"),
                        element(707, "AXButton", ko ? "설정을 복제한 새로운 트랙   ⌘D" : "New Track with Duplicate Settings   ⌘D")]
        if state != "missingGlobal" {
            controls.append(element(708, "AXCheckBox", ko ? "글로벌 트랙 보기/가리기   G" : "Show/Hide Global Tracks   G"))
        }
        if state == "unknown" { controls.append(element(709, "AXCheckBox", "Other   H")) }
        if state == "shown" || state == "hidden" {
            let hide = element(710, "AXCheckBox", ko ? "가려진 트랙 보기/가리기   H" : "Show/Hide Hidden Tracks   H")
            b.setAttribute(hide, kAXValueAttribute, state == "shown" ? 1 : 0)
            controls.append(hide)
        }
        b.setChildren(group, controls)
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueResultHandler: { item, attribute in
            if state == "failed", attribute == kAXDescriptionAttribute as String,
               CFEqual(item, b.element(708)) { return .failure(.malformedAttribute) }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let surface = AXTrackStackSurface(runtime: runtime)
        let rows = try #require(surface.rows())
        #expect(rows.count == 4)
        if state == "shown" || state == "absent" {
            #expect(surface.completePopulation(rows))
        } else {
            #expect(!surface.completePopulation(rows))
            let body = Self.json(TrackStackEngine.create(surface, kind: .folder, indices: [2, 3]))
            #expect(body["reason"] as? String == (state == "hidden" ? "hidden_tracks_out_of_sight" : "hidden_tracks_unreadable"))
        }
        let legacy = AXLogicProElements.hiddenTrackViewRead(headers: f.rows, in: f.window, runtime: runtime)
        if state == "hidden" || state == "shown" {
            let view = try #require(legacy)
            if state == "shown" { #expect(view.shown) } else { #expect(!view.shown) }
        } else {
            #expect(legacy == nil)
        }
    }

    @Test func refuseIncompleteRail() {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        logic.complete = false
        #expect(!TrackStackEngine.flatten(logic, index: 0).isSuccess)
        #expect(!TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]).isSuccess)
        #expect(logic.stackCounter == 1)
    }

    @Test func missingProjectCannotAuthorizeSelectionOrDisclosure() {
        let logic = FakeLogic(["A", "B", "C"])
        logic.document = nil
        let result = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        #expect(!result.isSuccess)
        #expect(logic.selected.isEmpty && logic.log.isEmpty)
        logic.document = "fixture"
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let toggles = logic.toggles
        logic.document = nil
        #expect(!TrackStackEngine.flatten(logic, index: 0).isSuccess)
        #expect(logic.toggles == toggles)
    }

    @Test func unreadPeerDuringSelection() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        logic.afterSelection = { $0.unreadMute = "C" }
        let result = TrackStackEngine.flatten(logic, index: 0)
        #expect(result.isSuccess)
        let unread = try #require(Self.json(result)["unverified_relationships"] as? [String])
        #expect(unread.contains("C: mute unread after"))
    }

    @Test func replacedBeforeSelection() {
        let logic = FakeLogic(["A", "B", "C"])
        logic.onRoutes = { live in
            live.onRoutes = nil
            let old = live.root.children.removeFirst()
            live.add(FakeLogic.Node(old.name), to: live.root, at: 0)
        }
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]))
        #expect(body["reason"] as? String == "track_order_changed")
        #expect(logic.log.isEmpty)
    }

    @Test(arguments: [false, true])
    func unrelatedEditOnlyBlocksCompensation(insertPeer: Bool) throws {
        let logic = FakeLogic(["A", "B", "C"])
        let made = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]))
        let id = try #require(UUID(uuidString: made["folder_receipt"] as? String ?? ""))
        let peer = try #require(logic.node("C"))
        peer.name = "D"
        if insertPeer { logic.add(FakeLogic.Node("Peer"), to: logic.root, at: 0) }
        let index = insertPeer ? 1 : 0
        #expect(!TrackStackEngine.flatten(logic, index: index, compensating: id).isSuccess)
        #expect(TrackStackEngine.flatten(logic, index: index).isSuccess)
        let expected = insertPeer ? ["Peer", "A", "B", "D"] : ["A", "B", "D"]
        #expect(logic.visible.map(\.name) == expected)
    }

    @Test func editedBeforeFlatten() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let folder = try #require(logic.node("Sub 1"))
        logic.add(FakeLogic.Node("External"), to: folder)
        #expect(!TrackStackEngine.flatten(logic, index: 0).isSuccess)
        #expect(logic.root.children.first === folder)
    }

    @Test(arguments: [true, false])
    func ownedInverse(contiguous: Bool) throws {
        let logic = FakeLogic(["A", "B", "C"])
        try #require(logic.select(rows: [2]))
        logic.afterFlatten = { _ = $0.select(rows: [0, 1]) }
        let result = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, contiguous ? 1 : 2]))
        let id = try #require(UUID(uuidString: result["folder_receipt"] as? String ?? ""))
        #expect(!TrackStackEngine.flatten(logic, index: 0, compensating: UUID()).isSuccess)
        let restored = TrackStackEngine.flatten(logic, index: 0, compensating: id)
        #expect(channelResultIsVerified(restored))
        #expect(logic.rows()?.map(\.selected) == [false, false, true])
        #expect(logic.visible.map(\.name) == ["A", "B", "C"])
    }

    @Test(arguments: [true, false])
    func nestedFolderWithoutPan(unreadable: Bool) throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        if unreadable { logic.unreadMute = "B" }
        let result = TrackStackEngine.flatten(logic, index: 0)
        #expect(result.isSuccess)
        #expect(logic.log.contains("flattened Sub 2"))
        if unreadable {
            let unread = try #require(Self.json(result)["unverified_relationships"] as? [String])
            #expect(unread.contains("B: mute unread before and after"))
        }
    }

    @Test func changedAfterRouteSample() {
        let logic = FakeLogic(["A", "B", "C"])
        logic.onRoutes = { live in
            if live.stackCounter > 0 && live.visible.count == 4 {
                live.onRoutes = { $0.differentOutput = true }
            }
        }
        #expect(!TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]).isSuccess)
    }

    @Test(arguments: ["strip", "output", "header", "all"])
    func unreadRelationships(field: String) throws {
        let logic = FakeLogic(["A", "B", "C"])
        logic.missingFolderStrip = field == "strip"
        logic.rebuild = field == "header"
        logic.unreadableRoutes = field == "all"
        logic.onRoutes = { live in
            if live.stackCounter > 0 { live.missingOutput = field == "output" }
        }
        let creation = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        #expect(creation.isSuccess)
        #expect(logic.toggles == 2)
        let missing = try #require(Self.json(creation)["unverified_relationships"] as? [String])
        #expect(missing.contains(where: { $0.contains(field == "all" ? "strip" : field) }))
        logic.afterFlatten = { live in
            live.ids = live.ids.mapValues { $0 + 100 }
            live.unreadMute = "A"
        }
        let flat = TrackStackEngine.flatten(logic, index: 0)
        #expect(flat.isSuccess)
        let unread = try #require(Self.json(flat)["unverified_relationships"] as? [String])
        #expect(unread.contains(where: { $0.contains("A: header") }))
        #expect(unread.contains(where: { $0.contains("A: mute") }))
    }

    @Test(arguments: [true, false])
    func lostSend(creating: Bool) throws {
        let logic = FakeLogic(["A", "B", "C"])
        logic.withSend = true
        logic.onRoutes = { live in
            if creating && live.stackCounter > 0 { live.withSend = false }
        }
        let creation = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        logic.afterFlatten = { $0.withSend = false }
        let result = creating ? creation : TrackStackEngine.flatten(logic, index: 0)
        #expect(!result.isSuccess)
        let failures = try #require(Self.json(result)["failed_checks"] as? [[String: String]])
        let send = try #require(failures.first(where: { $0["field"] == "sends" }))
        #expect(send["row"] == "A")
        let previous = try #require(send["before"])
        #expect(previous.contains("Bus 8"))
        #expect(send["after"] == "[]")
    }

    @Test("969: membership alone cannot verify a changed output", arguments: [TrackStackKind.folder, .summing])
    func wrongMemberRoute(_ kind: TrackStackKind) {
        let logic = FakeLogic(["A", "B", "C"])
        logic.misrouteAfterCreate = true
        let body = Self.json(TrackStackEngine.create(logic, kind: kind, indices: [0, 1]))
        #expect(body["reason"] as? String == "created_stack_mismatch")
        #expect(logic.stackCounter == 1)
    }

    @Test("969: refuse mixed destinations before sending Create")
    func mixedDestinations() {
        let logic = FakeLogic(["A", "B", "C"])
        logic.differentOutput = true
        let body = Self.json(TrackStackEngine.create(logic, kind: .summing, indices: [0, 1]))
        #expect(body["reason"] as? String == "no_common_output")
        #expect(logic.log.isEmpty && logic.selected.isEmpty)
    }

    @Test("969: a summing receipt binds both outputs to the one host-created return")
    func summingReceipt() {
        let logic = FakeLogic(["A", "B", "C"])
        let body = Self.json(TrackStackEngine.create(logic, kind: .summing, indices: [0, 1]))
        #expect(body["summing_bus"] as? Int == 1)
        #expect(body["summing_output"] as? String == "stereo_output")
        #expect(logic.stackCounter == 1)
    }

    @Test("969: a concurrent reorder during selection stops Create")
    func orderChanged() {
        let logic = FakeLogic(["A", "B", "C"])
        logic.afterSelection = { $0.root.children.swapAt(0, 1) }
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 2]))
        #expect(body["reason"] as? String == "selection_not_exact")
        #expect(logic.log.isEmpty)
    }

    @Test("969: a user-filled folder is left intact")
    func changedMembership() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let folder = try #require(logic.node("Sub 1"))
        logic.afterSelection = { $0.add(FakeLogic.Node("External"), to: folder) }
        let body = Self.json(TrackStackEngine.flatten(logic, index: 0))
        #expect(body["state"] as? String == "C")
        #expect(logic.root.children.first === folder)
        #expect(folder.children.map(\.name) == ["A", "B", "External"])
        #expect(folder.collapsed)
    }

    @Test func changedMembershipWithoutReordering() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let folder = try #require(logic.node("Sub 1"))
        logic.afterSelection = { live in
            let peer = live.root.children.removeLast()
            live.add(peer, to: folder)
        }
        let body = Self.json(TrackStackEngine.flatten(logic, index: 0))
        #expect(body["reason"] as? String == "membership_changed")
        #expect(logic.root.children.first === folder)
        #expect(folder.collapsed)
    }

    @Test func unreadFlattenOutput() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        logic.afterFlatten = { $0.missingOutput = true }
        let flat = TrackStackEngine.flatten(logic, index: 0)
        #expect(flat.isSuccess)
        let unread = try #require(Self.json(flat)["unverified_relationships"] as? [String])
        #expect(unread.contains("A: output unread after"))
        let verified = try #require(Self.json(flat)["track_routes_verified"] as? Bool)
        #expect(!verified)
    }

    /// #1688, 13.0.1, 2026-12-28: twelve strips outside the Mixer's view said "output" before the stack and "Stereo Out" after it.
    @Test func aStripNotDrawnYetNamesNoDestination() {
        func strip(_ output: String) -> AuxBus.Strip {
            AXTrackStackSurface.drawn(AuxBus.Strip(name: "Snare 02", input: .source("Input 1"), output: .destination(output), sends: []))
        }
        #expect(strip("output").output == .unreadable)
        #expect(strip("Stereo Out").output == .destination("Stereo Out"))
        var checks = TrackStackEngine.Checks()
        checks.routes("Snare 02", strip("output"), strip("Stereo Out"))
        #expect(checks.failed.isEmpty && !checks.routesVerified)
        checks.routes("Snare 02", strip("Bus 3"), strip("Stereo Out"))
        #expect(checks.failed.count == 1)
    }

    @Test("969: flatten must also preserve descendants of a folded child")
    func hiddenDescendantChanged() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let hidden = try #require(logic.node("B"))
        logic.afterFlatten = { _ in hidden.name = "External" }
        let body = Self.json(TrackStackEngine.flatten(logic, index: 0))
        #expect(body["reason"] as? String == "flatten_readback_mismatch")
        #expect(hidden.name == "External")
    }

    @Test func mutedFolderWaitsForVisibleMuteRead() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let header = try #require(logic.visible.first)
        header.muted = true
        header.collapsed = false
        logic.unreadMute = "A"
        logic.onMuteWait = { $0.unreadMute = nil }
        let flat = TrackStackEngine.flatten(logic, index: 0)
        #expect(flat.isSuccess)
        #expect(logic.visible.map(\.name) == ["A", "B", "C"])
    }

    @Test func mutedFolderRequiresHeaderButReportsBlinkingMember() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let original = try TrackStackEngine.readStructure(logic, routing: true).get()
        var current = original
        current.entries[1].row.muted = nil
        let checks = try #require(TrackStackEngine.replacementChecks(original, current, header: 0))
        #expect(checks.unread.contains("A: mute unread after"))
        current.entries[1].row.muted = true
        #expect(TrackStackEngine.replacementChecks(original, current, header: 0) == nil)
        current = original
        current.entries[0].row.muted = nil
        #expect(TrackStackEngine.replacementChecks(original, current, header: 0) == nil)
        current = original
        current.entries[1].parent = nil
        #expect(TrackStackEngine.replacementChecks(original, current, header: 0) == nil)
    }

    @Test("969: nonadjacent folder membership and inverse retain the physical siblings")
    func folderRoundTrip() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let original = logic.visible
        for order in [[0, 2, 1, 3], [0, 1, 2, 3]] {
            let create = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 2]))
            let reread = try #require(create["reread_required"] as? Bool)
            #expect(reread)
            let flatten = Self.json(TrackStackEngine.flatten(logic, index: 0))
            #expect(flatten["state"] as? String == "A")
            #expect(flatten["before"] != nil && flatten["after"] != nil)
            #expect(logic.visible.elementsEqual(order.map { original[$0] }, by: { $0 === $1 }))
        }
    }

    @Test("create folder and summing: kind, name, exact members and order read back")
    func createBoth() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let summing = Self.json(TrackStackEngine.create(logic, kind: .summing, indices: [3, 2]))
        #expect(summing["state"] as? String == "A")
        let s = try #require(summing["stack"] as? [String: Any])
        #expect(s["kind"] as? String == "summing")
        #expect(s["members"] as? [String] == ["C", "D"])
        #expect(s["header"] as? String == "Sum 1")
        let folder = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]))
        #expect(folder["state"] as? String == "A")
        let f = try #require(folder["stack"] as? [String: Any])
        #expect(f["kind"] as? String == "folder")
        #expect(f["members"] as? [String] == ["A", "B"])
        #expect(try #require(f["collapsed"] as? Bool))
    }

    @Test(arguments: ["", "  ", "0"])
    func createdNameMustRead(_ value: String) {
        let logic = FakeLogic(["A", "B", "C"])
        logic.createdName = value
        let result = Self.json(TrackStackEngine.create(logic, kind: .summing, indices: [1, 2]))
        #expect(result["state"] as? String == "C")
    }

    @Test(arguments: ["flat", "expanded", "collapsed"])
    func noncontiguousCreateMovesSelectedSubtreesInOrder(_ shape: String) throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let nested = try #require(logic.node("C"))
        if shape != "flat" {
            nested.kind = .folder
            nested.collapsed = shape == "collapsed"
            logic.add(FakeLogic.Node("Child"), to: nested)
        }
        let body = Self.json(TrackStackEngine.create(logic, kind: .summing, indices: [2, 0]))
        #expect(body["state"] as? String == "A")
        let tracks = try #require(body["tracks"] as? [[String: Any]])
        let expected = ["Sum 1", "A", "C"] + (shape == "flat" ? [] : ["Child"]) + ["B", "D"]
        #expect(tracks.compactMap { $0["name"] as? String } == expected)
    }

    @Test("create refuses tracks of different nesting levels before any change")
    func createDifferentLevels() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .summing, indices: [1, 2])   // Sum 1 > B, C (expanded)
        logic.log.removeAll()
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 2]))   // A and member B
        #expect(body["reason"] as? String == "different_nesting_levels")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(logic.log.isEmpty)
    }

    @Test("create failing in the sheet cancels it and reports the residual state, without Undo")
    func createSheetFailure() throws {
        let logic = FakeLogic(["A", "B"])
        logic.createButtonWorks = false
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]))
        #expect(body["reason"] as? String == "create_sheet_choice_failed")
        #expect(logic.log == ["create-menu", "cancel"])
        #expect(!logic.sheetIsOpen())
        #expect(logic.rows()!.map(\.name) == ["A", "B"])
        #expect(body["residual_state"] != nil)
    }

    @Test("a sheet that stays open after Create is cancelled and reported")
    func createSheetStaysOpen() throws {
        let logic = FakeLogic(["A", "B"])
        logic.createLeavesTheSheet = true
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]))
        #expect(body["reason"] as? String == "create_sheet_stayed_open")
        #expect(logic.log == ["create-menu", "cancel"])
        #expect(!logic.sheetIsOpen())
        #expect(logic.rows()!.map(\.name) == ["A", "B"])
    }

    @Test("create with a selection the Mixer will not take sends no stack command")
    func createSelectionFailure() throws {
        let logic = FakeLogic(["A", "B"])
        logic.mixerSelects = false
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]))
        #expect(body["reason"] as? String == "selection_not_exact")
        #expect(logic.log.isEmpty)
    }

    // MARK: Flatten

    @Test("flatten a collapsed folder stack: every member and attribute is still there, header gone")
    func flattenFolder() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        logic.node("B")!.muted = true
        let body = Self.json(TrackStackEngine.flatten(logic, index: 0))
        #expect(body["state"] as? String == "A")
        #expect(logic.rows()!.map(\.name) == ["A", "B", "C"])
        #expect(try #require(logic.rows()![1].muted))
    }

    @Test("flatten on a summing stack is refused before any change")
    func summingRefused() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .summing, indices: [0, 1])
        logic.log.removeAll()
        for result in [TrackStackEngine.flatten(logic, index: 0)] {
            let body = Self.json(result)
            #expect(body["reason"] as? String == "summing_stack_preservation_unprovable")
            #expect(!(try #require(body["write_attempted"] as? Bool)))
        }
        #expect(logic.log.isEmpty)
        #expect(logic.rows()!.map(\.name) == ["Sum 1", "A", "B", "C"])
    }

    // MARK: Review #1734 blockers

    @Test func automationBelongsToTheHeaderAlone() throws {
        typealias Fixture = Issue884OfflineTimelineTests
        let data = try Fixture.project(Fixture.fader(42240, 70))
        let object = try data.trackObject(forChannel: "Audio 1").uuid
        let automated = try #require(TrackStackEngine.folderHasPoints(data, object: object))
        #expect(automated)
        let clean = try Fixture.project()
        let empty = try #require(TrackStackEngine.folderHasPoints(clean, object: object))
        #expect(!empty)
        #expect(TrackStackEngine.folderHasPoints(clean, object: [UInt8](repeating: 7, count: 16)) == nil)
    }

    @Test func changedFolderApprovalVetoesFlatten() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let result = TrackStackEngine.flatten(logic, index: 0, approving: { _ in false })
        #expect(Self.json(result)["reason"] as? String == "folder_changed")
        #expect(logic.visible.map(\.name) == ["Sub 1", "C"])
    }

    @Test func failedReplacementRestoresOriginalAfterPasses() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let structure = try TrackStackEngine.readStructure(logic).get()
        let change = try #require(TrackStackEngine.folderChange(in: structure, header: 0, positions: [4],
            adding: true, stopped: true, color: 45, automation: .read, hasPoints: false))
        #expect(channelResultIsVerified(TrackStackEngine.flatten(logic, index: 0)))
        let flat = try #require(logic.rows())
        #expect(channelResultIsVerified(TrackStackEngine.move(logic, from: flat, to: [0, 1, 3, 2])))
        logic.mixerSelects = false
        #expect(!TrackStackEngine.create(logic, kind: .folder, indices: [0, 1, 2]).isSuccess)
        logic.mixerSelects = true
        let current = try #require(logic.rows())
        let restored = change.original.compactMap { change.order.firstIndex(of: $0) }
        #expect(channelResultIsVerified(TrackStackEngine.move(logic, from: current, to: restored)))
        logic.createdName = change.header.name
        #expect(channelResultIsVerified(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])))
        let after = try TrackStackEngine.readStructure(logic).get()
        #expect(after.entries.map { $0.row.name } == structure.entries.map { $0.row.name })
        #expect(after.stacks == structure.stacks)
    }

    /// Logic saves "Sub 1" for a folder's strip in every language but counts by the localized name, so in Korean the new
    /// folder's strip is "Sub 1" beside the "Sub 1" the flattened folder left behind (S52-cto-969ko, 13.0.1).
    @Test func aLeftoverStripWithTheSameLabelDoesNotHideTheNewFolder() throws {
        typealias Edit = LogicProjectData
        let flat = try LogicProjectData(bytes: OfflineOrganizeTests.projectBytes(["A", "B", "C"]))
        func snapshot(_ data: LogicProjectData) throws -> SavedTrackColor.Snapshot {
            let rows = try OfflineOrganize.rows(data)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data(data.bytes).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return try .init(data: data, bundleID: "same", stamp: .init(url), sha: "", rows: rows,
                             visible: Array(rows.indices), rail: [])
        }
        var old = flat
        try old.createTrackStack(name: "Room", members: ["Audio 1", "Audio 2"])
        let saved = try snapshot(old)

        var new = flat
        try new.createTrackStack(name: "서브 1", members: ["Audio 1", "Audio 2", "Audio 3"])
        let single = try new.routedChannel("Sub 1")
        let strip = try #require(new.records.first { new.isMixerRecord($0) && $0.owner == single.owner })
        var leftover = Array(new.bytes[strip.start..<strip.end])
        leftover.replaceSubrange((leftover.count - 48)..<(leftover.count - 32), with: [UInt8](repeating: 0x33, count: 16))
        Edit.put16(&leftover, 14, 1234)
        var bytes = new.bytes
        bytes.insert(contentsOf: leftover, at: strip.end)
        // Logic gives every track, the folder's too, a sequence for its automation.
        typealias Timeline = Issue884OfflineTimelineTests
        let id = try new.trackObject(uuid: single.own).objectID
        func file(_ lanes: [UInt8]) throws -> LogicProjectData {
            typealias Regions = Timeline.Regions
            let root = Regions.line([0: 0x20], u32: [4: 38400]) + Regions.line([7: 0x88], u32: [0: 900])
            var whole = bytes + Timeline.sequence("Track Automation Root Folder", slot: 896, object: 0, root)
                + Timeline.sequence("*오토메이션", slot: 900, object: id, lanes)
            Edit.put32(&whole, 16, whole.count - 24)
            return try LogicProjectData(bytes: whole)
        }
        let both = try file([])
        #expect(both.channels().filter { $0.label == "Sub 1" }.count == 2)

        // By label it stays refused. By UUID it is the one folder.
        #expect(throws: LogicProjectData.Failure.self) { try both.trackObject(forChannel: "Sub 1") }
        #expect(throws: LogicProjectData.Failure.self) { try both.automationHome(channel: "Sub 1") }
        let after = try snapshot(both), header = after.reading(0)
        #expect(header.strip == "Sub 1")
        #expect(header.object == single.own)
        let points = try #require(TrackStackEngine.folderHasPoints(both, object: single.own))
        #expect(!points)

        // The way back may take it away, with or without a first reading; never the old folder or another row.
        for made in [nil, header] {
            let owned = TrackStackEngine.ownsReplacement(after, index: 0, before: saved, made: made)
            #expect(owned)
        }
        let original = TrackStackEngine.ownsReplacement(after, index: 0, before: after, made: nil)
        #expect(!original)
        let member = TrackStackEngine.ownsReplacement(after, index: 1, before: saved, made: nil)
        #expect(!member)
        let other = TrackStackEngine.ownsReplacement(after, index: 0, before: saved, made: saved.reading(1))
        #expect(!other)
        let automated = try TrackStackEngine.ownsReplacement(snapshot(file(Timeline.fader(42240, 70))), index: 0, before: saved, made: header)
        #expect(!automated)
    }

    @Test func aReplacementAlreadyNamedIsNotNamedAgain() async throws {
        let logic = FakeLogic(["A", "B", "C"])
        let made = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        let named = await TrackStackEngine.nameCreated(made, on: logic, name: "Lvl100") { i, name in
            logic.visible[i].name = name
            return true
        }
        let after = try await TrackStackEngine.configureReplacement(named, on: logic, index: 0, name: "Lvl100",
            muted: false, solo: false, held: { _ in try #require(logic.rows()?.first) }, select: { _ in true },
            write: { _, _ in .error("no control differs") }, rename: { _, _ in Issue.record("named twice"); return false })
        #expect(channelResultIsVerified(after))
    }

    @Test func dirtyReplacementNeedsAFreshSavedReading() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try SavedTrackColorTests.Document(dir)
        let saved = try doc.reader.read(doc.url.path)
        doc.dirty = true
        let failed = await TrackStackEngine.savedReplacement(path: doc.url.path, reader: doc.reader, save: { _ in false })
        #expect(failed == nil)
        let fresh = await TrackStackEngine.savedReplacement(path: doc.url.path, reader: doc.reader, save: { _ in
            doc.dirty = false
            return true
        })
        #expect(fresh?.reading(0).row_uuid == saved.reading(0).row_uuid)
    }

    @Test(arguments: [true, false])
    func recoverCreatedReplacementWhenRenameFails(took: Bool) async throws {
        let logic = FakeLogic(["A", "B", "C"])
        let made = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1, 2])
        let raw = try #require(Self.json(made)["folder_receipt"] as? String)
        let receipt = try #require(UUID(uuidString: raw))
        let failed = await TrackStackEngine.nameCreated(made, on: logic, name: "Drums") { i, name in
            if took { logic.visible[i].name = name }
            return false
        }
        #expect(!channelResultIsVerified(failed))
        let members = ["A", "B", "C"]
        let blocked = TrackStackEngine.flattenReplacement(logic, index: 0, receipt: receipt, members: members, name: "Drums") { false }
        #expect(!channelResultIsVerified(blocked))
        let recovered = TrackStackEngine.flattenReplacement(logic, index: 0, receipt: receipt, members: members, name: "Drums") { true }
        #expect(channelResultIsVerified(recovered))
        logic.createdName = "Drums"
        #expect(channelResultIsVerified(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])))
        let after = try TrackStackEngine.readStructure(logic).get()
        #expect(after.stacks.first?.members == [1, 2])
    }

    @Test func replacementMutesBeforeReusingLeftoverStripName() async throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let made = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1, 2, 3])
        var selections: [Int] = []
        let named = try await TrackStackEngine.configureReplacement(made, on: logic, index: 0, name: "Room",
            muted: true, solo: false, held: { _ in
                let rows = try #require(logic.rows())
                return try #require(rows.first)
            }, select: { selections.append($0); return true }, write: { operation, params in
                #expect(operation == "track.set_mute")
                #expect(selections == [0])
                #expect(params["enabled"] == "true")
                #expect(logic.visible[0].name == "Sub 1")
                logic.visible[0].muted = true
                return .success(HonestContract.encodeStateA(extras: [:]))
            }) { i, name in
                guard logic.visible[i].muted else { return false }
                logic.visible[i].name = name
                return true
            }
        #expect(channelResultIsVerified(named))
        #expect(logic.visible.map(\.name) == ["Room"])
    }

    @Test func replacementWithALevelIsNamedTwice() async throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let made = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1, 2, 3])
        // The old folder's strip is still in the Mixer: neither strip can be selected by the name both carry.
        let interim = try #require(TrackStackEngine.interimName(besides: ["Room", "Room", "Lvl100", "Lvl101 b"]))
        #expect(interim == "Lvl102")
        #expect(interim.utf8.count <= 6)
        #expect(TrackStackEngine.interimName(besides: (100..<200).map { "Lvl\($0)" }) == nil)
        func rename(_ i: Int, _ name: String) async -> Bool { logic.visible[i].name = name; return true }
        let named = try await TrackStackEngine.configureReplacement(made, on: logic, index: 0, name: interim,
            muted: false, solo: false, held: { _ in try #require(logic.rows()?.first) }, select: { _ in true },
            write: { _, _ in .error("no control differs") }, rename: rename)
        #expect(channelResultIsVerified(named))
        #expect(logic.visible.map(\.name) == [interim])
        let final = await TrackStackEngine.nameCreated(named, on: logic, name: "Room", rename: rename)
        #expect(channelResultIsVerified(final))
        #expect(logic.visible.map(\.name) == ["Room"])
    }

    @Test func replacementReportsAmbiguousMuteStrip() throws {
        let result = ChannelResult.error(HonestContract.encodeStateC(error: .selectionNotExclusive,
            hint: "No strip", extras: ["mixer_refusal": "no_strip_selected_target", "selection_restored": true]))
        do {
            try TrackStackEngine.RebuildFailure.setter("track.set_mute", 0, "true", result)
            Issue.record("Ambiguous strip accepted")
        } catch let failure as TrackStackEngine.RebuildFailure {
            #expect(failure.reason.contains("mixer_refusal=no_strip_selected_target"))
        }
        let inner = HonestContract.encodeStateC(error: .selectionNotExclusive, hint: "Several tracks are selected.")
        let wrapped = ChannelResult.error(HonestContract.encodeStateC(error: .channelsExhausted, hint: "No channel",
            extras: ["last_error": inner, "ax_refusal": ["error": "element_not_found"]]))
        do {
            try TrackStackEngine.RebuildFailure.setter("mixer.set_volume", 0, "-6.0", wrapped)
            Issue.record("Exhausted channels accepted")
        } catch let failure as TrackStackEngine.RebuildFailure {
            #expect(failure.reason.contains("channels_exhausted last_error=selection_not_exclusive ax_error=element_not_found"))
        }
    }

    @Test func rebuildSetterAndRecoveryReasons() throws {
        typealias Failure = TrackStackEngine.RebuildFailure
        let result = ChannelResult.success(HonestContract.encodeStateB(reason: .readbackMismatch,
            extras: ["observed": false, "selection_restored": true, "name": "Private"]))
        let reason: String
        do {
            try Failure.setter("track.set_mute", 0, "true", result)
            Issue.record("Unverified mute accepted")
            return
        } catch let error as Failure { reason = error.reason }
        #expect(reason == "track=0 track.set_mute unverified readback_mismatch selection_restored=true expected=true actual=false")
        for recovery in [nil, "track=2 arrange_unknown_row"] {
            let body = Self.json(TrackStackEngine.replacementFailure(reason, recovery: recovery, leftovers: [], actual: []))
            #expect(body["state"] as? String == "B")
            #expect(body["observation"] as? String == reason)
            #expect(body["restore_observation"] as? String == recovery)
            let restored = try #require(body["original_restored"] as? Bool)
            #expect((restored ? "restored" : "not") == (recovery == nil ? "restored" : "not"))
        }
        try Failure.setter("track.set_mute", 0, "true", .success(HonestContract.encodeStateA(extras: [:])))
    }

    @Test func rebuildLaterLevelCannotVerifyFailedSetter() throws {
        let row = TrackStackRow(name: "Private", isStackHeader: true, levelDB: "-6.0")
        let failed = ChannelResult.error(HonestContract.encodeStateB(reason: .readbackUnavailable))
        do {
            try TrackStackEngine.RebuildFailure.setter("mixer.set_volume", 0, "-6.0", failed) { row }
            Issue.record("A later sample overrode a failed setter")
        } catch let error as TrackStackEngine.RebuildFailure {
            #expect(error.reason == "track=0 mixer.set_volume failed readback_unavailable header=-6.0 expected=-6.0 actual=unread")
        }
    }

    @Test func rebuildHeaderReasons() throws {
        typealias Failure = TrackStackEngine.RebuildFailure
        let expected = TrackStackRow(name: "Private", isStackHeader: true, muted: true, levelDB: "-6.0", pan: nil)
        try Failure.header(2, expected: expected, actual: expected)
        var row = expected
        func check(_ message: String) throws {
            do {
                try Failure.header(2, expected: expected, actual: row)
                Issue.record("Changed header accepted")
            } catch let error as Failure { #expect(error.reason == "track=2 " + message) }
        }
        row.levelDB = "0.0"
        try check("level_db expected=-6.0 actual=0.0")
        row.muted = nil
        try check("mute expected=true actual=unread")
        row.name = "Other"
        try check("header_name_changed")
    }

    @Test func membershipOrderAndRollback() throws {
        let logic = FakeLogic(["X", "A", "B", "C", "D"])
        #expect(TrackStackEngine.create(logic, kind: .folder, indices: [1, 2]).isSuccess)
        let structure = try TrackStackEngine.readStructure(logic).get()
        func change(_ positions: [Int], adding: Bool = true) -> TrackStackEngine.FolderChange? {
            TrackStackEngine.folderChange(in: structure, header: 1, positions: positions, adding: adding,
                stopped: true, color: 45, automation: .read, hasPoints: false)
        }
        let addition = try #require(change([5, 4]))
        #expect(addition.members == [2, 3, 4, 5])
        #expect(change([0])?.members == [0, 2, 3])
        let already = try #require(change([2]))
        #expect(already.unchanged)
        let removal = try #require(change([2], adding: false))
        #expect(removal.order == [0, 3, 2, 4, 5])
        #expect(removal.recovery(from: removal.order) == [[0, 2]])
        #expect(change([2, 3], adding: false) == nil)
        #expect(change([5], adding: false) == nil)
    }

    @Test func membershipNeedsAReadableUnautomatedFolder() throws {
        let logic = FakeLogic(["A", "B", "C"])
        #expect(TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]).isSuccess)
        let structure = try TrackStackEngine.readStructure(logic).get()
        func allowed(_ s: TrackStackStructure, stopped: Bool = true, color: Int? = 45,
                     mode: AutomationMode? = .read, points: Bool? = false) -> Bool {
            TrackStackEngine.folderChange(in: s, header: 0, positions: [3], adding: true, stopped: stopped,
                                         color: color, automation: mode, hasPoints: points) != nil
        }
        #expect(allowed(structure))
        #expect(!allowed(structure, stopped: false))
        #expect(!allowed(structure, mode: .touch))
        #expect(!allowed(structure, mode: nil))
        #expect(!allowed(structure, points: true))
        #expect(!allowed(structure, points: nil))
        #expect(!allowed(structure, color: nil))
        var s = structure
        s.entries[0].row.levelDB = nil
        #expect(!allowed(s))
        s = structure
        s.entries[3].parent = 2
        #expect(!allowed(s))
        s = structure
        s.entries[1].row.isStackHeader = true
        #expect(!allowed(s))
        s = structure
        s.stacks[0].kind = .summing
        #expect(!allowed(s))
    }

    @Test(arguments: [true, false])
    func namingAStack(accepted: Bool) async throws {
        let logic = FakeLogic(["A", "B", "C"])
        #expect(!TrackStackEngine.create(logic, kind: .folder, indices: [0, 1], name: "").isSuccess)
        #expect(logic.log.isEmpty)
        let result = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1], name: "보컬")
        let named = await TrackStackEngine.nameCreated(result, on: logic, name: "보컬") { index, name in
            if accepted { logic.visible[index].name = name }
            return accepted
        }
        #expect(Self.json(named)["state"] as? String == (accepted ? "A" : "B"))
        if !accepted { #expect(Self.json(named)["reason"] as? String == "stack_not_named") }
        #expect(logic.visible[0].name == (accepted ? "보컬" : "Sub 1"))
        #expect(TrackStackEngine.flatten(logic, index: 0).isSuccess)
    }

    @Test func everyOrderWithFixedFirst() throws {
        let start = Array(0..<5)
        func visit(_ prefix: [Int], _ remaining: [Int]) throws {
            if !remaining.isEmpty {
                for i in remaining { try visit(prefix + [i], remaining.filter { $0 != i }) }
                return
            }
            let passes = try #require(TrackStackEngine.passes(from: start, to: prefix))
            #expect(passes.count <= 4)
            var order = start
            for pass in passes {
                #expect(order.filter(pass.contains) == pass)
                order = TrackStackEngine.gathered(order, pass: pass)
            }
            #expect(order == prefix)
        }
        try visit([0], [1, 2, 3, 4])
        #expect(TrackStackEngine.passes(from: [0, 1], to: [1, 0]) == nil)
        #expect(TrackStackEngine.moving(start, indices: [4, 2], after: 0) == [0, 2, 4, 1, 3])
    }

    @Test func compensationUsesHeadersAfterDisclosureRestoration() throws {
        let logic = FakeLogic(["A", "B", "C"])
        try #require(channelResultIsVerified(TrackStackEngine.create(logic, kind: .folder, indices: [1, 2])))
        let before = try #require(logic.rows())
        logic.redrawOnRestore = true
        let structure = try TrackStackEngine.readStructure(logic, refreshingHeaders: true).get()
        let live = try #require(logic.rows())
        #expect(!before[0].stillBound(to: live[0]))
        #expect(structure.entries[0].row.stillBound(to: live[0]))
    }

    @Test(arguments: [false, true])
    func gatherWithOldFolderReportsUnreadRoutes(_ after: Bool) throws {
        let logic = FakeLogic(["A", "B", "C", "D", "E"])
        try #require(channelResultIsVerified(TrackStackEngine.create(logic, kind: .folder, indices: [3, 4])))
        let rows = try #require(logic.rows())
        logic.onRoutes = { live in live.missingOutput = (live.stackCounter > 1) == after }
        let result = TrackStackEngine.create(logic, kind: .folder, indices: [0, 2], held: rows)
        #expect(channelResultIsVerified(result))
        #expect(logic.stackCounter == 2)
        #expect(Self.json(result)["unverified_strips"] as? [String] == ["A"])
    }

    @Test func gatherWithOldFolderRejectsChangedRoute() throws {
        let logic = FakeLogic(["A", "B", "C", "D", "E"])
        try #require(channelResultIsVerified(TrackStackEngine.create(logic, kind: .folder, indices: [3, 4])))
        let rows = try #require(logic.rows())
        logic.onRoutes = { live in live.differentOutput = live.stackCounter > 1 }
        let result = TrackStackEngine.create(logic, kind: .folder, indices: [0, 2], held: rows)
        #expect(Self.json(result)["reason"] as? String == "created_stack_mismatch")
    }

    @Test func moveRestoresSelectionByNewPosition() throws {
        let logic = FakeLogic(["A", "B", "C"])
        try #require(logic.select(rows: [2]))
        logic.afterFlatten = { _ = $0.select(rows: [0, 1]) }
        let rows = try #require(logic.rows())
        let result = TrackStackEngine.move(logic, from: rows, to: [0, 2, 1])
        #expect(channelResultIsVerified(result))
        #expect(logic.rows()?.map(\.selected) == [false, true, false])
    }

    @Test func failedSecondFolderNameReturnsSelection() async throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        try #require(logic.select(rows: [0]))
        let made = TrackStackEngine.create(logic, kind: .folder, indices: [1, 2])
        let result = await TrackStackEngine.nameCreated(made, on: logic, name: "Drums") { i, _ in
            _ = logic.select(rows: [i])
            return false
        }
        #expect(!channelResultIsVerified(result))
        #expect(logic.rows()?.map(\.selected) == [true, false])
    }

    @Test func moveAndRestore() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let order = [0, 1, 3, 2]
        for expected in [["A", "B", "D", "C"], ["A", "B", "C", "D"]] {
            let rows = try #require(logic.rows())
            let moved = TrackStackEngine.move(logic, from: rows, to: order)
            #expect(channelResultIsVerified(moved))
            #expect(logic.visible.map(\.name) == expected)
        }
    }

    @Test func stopInsidePass() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        let rows = try #require(logic.rows())
        logic.playing = true
        #expect(!TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]).isSuccess)
        #expect(!TrackStackEngine.move(logic, from: rows, to: [0, 1, 3, 2]).isSuccess)
        #expect(logic.log.isEmpty)
        logic.playing = false
        let result = TrackStackEngine.move(logic, from: rows, to: [0, 1, 3, 2]) { logic.node("Sub 1") == nil }
        #expect(Self.json(result)["remaining_folder"] as? String == "Sub 1")
        logic.playing = true
        #expect(!TrackStackEngine.flatten(logic, index: 1).isSuccess)
    }

    @Test(arguments: [[0, 2], [0, 1], [1, 3]])
    func twinsByPosition(indices: [Int]) throws {
        let logic = FakeLogic(["X", "B", "X", "C"])
        let original = logic.visible
        #expect(TrackStackEngine.create(logic, kind: .folder, indices: indices).isSuccess)
        let header = try #require(logic.node("Sub 1"))
        #expect(header.children.map(ObjectIdentifier.init) == indices.map { ObjectIdentifier(original[$0]) })
        #expect(TrackStackEngine.flatten(logic, index: indices[0]).isSuccess)
        let order = Array(0..<indices[0]) + indices + (indices[0]..<4).filter { !indices.contains($0) }
        #expect(logic.visible.map(ObjectIdentifier.init) == order.map { ObjectIdentifier(original[$0]) })
    }

    @Test func orderedTwinsNeedTheMatchingMixerChild() {
        typealias Held = AccessibilityChannel.HeldSelectionAssociation
        let headers = ["X", "X", "Y"]
        #expect(Held.reportMatches(headers: headers, strips: headers, mode: "tracks", selected: 1, child: 1,
                                   ordered: true) == [0: 0, 1: 1, 2: 2])
        #expect(Held.reportMatches(headers: headers, strips: headers, mode: "tracks", selected: 1, child: 0,
                                   ordered: true) == nil)
    }

    @Test func unreadTwinRefused() {
        let logic = FakeLogic(["X", "B", "X"])
        logic.unknownHeader = "X"
        #expect(!TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]).isSuccess)
        #expect(logic.log.isEmpty)
    }

    @Test("STACK-2: an unread header status fails the read; an unread member attribute blocks flatten")
    func unreadEvidenceRefused() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        logic.unknownHeader = "Sub 1"
        let read = Self.json(TrackStackEngine.read(logic))
        #expect(read["reason"] as? String == "track_rail_unreadable")
        logic.unknownHeader = nil
        logic.unreadMute = "B"
        logic.log.removeAll()
        let flat = Self.json(TrackStackEngine.flatten(logic, index: 0))
        #expect(flat["reason"] as? String == "member_attributes_unreadable")
        #expect(!logic.log.contains { $0.hasPrefix("flattened") })
        #expect(logic.rows()!.map(\.name) == ["Sub 1", "C"])
    }

    @Test(arguments: [true, false])
    func renamedNestedStackCannotStrandAnOpenedOuterStack(initiallyCollapsed: Bool) throws {
        let logic = FakeLogic(["Before", "After"])
        let outer = FakeLogic.Node("Outer", kind: .folder); outer.collapsed = true
        let inner = FakeLogic.Node("Renamed", kind: .summing); inner.collapsed = initiallyCollapsed
        logic.add(outer, to: logic.root, at: 1)
        logic.add(inner, to: outer)
        logic.add(FakeLogic.Node("Member"), to: inner)
        logic.staleStripNames = [inner.name]
        let before = try #require(logic.rows())
        let body = Self.json(TrackStackEngine.read(logic))
        #expect(body["reason"] as? String == "stack_disclosure_unavailable")
        #expect(logic.toggles == 2)
        #expect(logic.rows() == before)
        if initiallyCollapsed {
            #expect(inner.collapsed)
        } else {
            #expect(!inner.collapsed)
        }
    }

    @Test func onlyRevealedStackNamesMayDifferDuringOuterRestoration() {
        let closed = TrackStackRow(name: "Outer", isStackHeader: true, collapsed: true)
        var open = closed
        open.collapsed = false
        let inner = TrackStackRow(name: "Inner", isStackHeader: true, collapsed: true)
        let peer = TrackStackRow(name: "Peer", isStackHeader: true, collapsed: true)
        let member = TrackStackRow(name: "Member", isStackHeader: false)
        let before = [closed, peer]
        let expanded = [open, member, inner, peer]
        func permits(_ rows: [TrackStackRow], _ index: Int, _ original: [TrackStackRow]?) -> Bool {
            AXTrackStackSurface.permitsStripNameMismatch(
                rows: rows, index: index, disclosure: 0, restoring: original, onlySelectedStrip: { false })
        }
        #expect(permits(expanded, 2, before))
        #expect(!permits(expanded, 2, nil))
        #expect(!permits(expanded, 0, before))
        #expect(!permits(expanded, 1, before))
        #expect(!permits(expanded, 3, before))
        #expect(!permits([open, member, inner, member], 2, before))
        #expect(!permits([closed, member, inner, peer], 2, before))
        #expect(!permits(expanded, 2, [peer, peer]))
    }

    @Test("STACK-3: a failed nested read closes the outer stack it opened")
    func nestedReadFailureUnwinds() throws {
        let logic = FakeLogic(["A"])
        let outer = FakeLogic.Node("Sub 1", kind: .folder); outer.collapsed = true
        let inner = FakeLogic.Node("Sub 2", kind: .folder); inner.collapsed = true
        logic.add(outer, to: logic.root); logic.add(inner, to: outer); logic.add(FakeLogic.Node("M"), to: inner)
        logic.refuseToggleOf = "Sub 2"
        let body = Self.json(TrackStackEngine.read(logic))
        #expect(body["reason"] as? String == "stack_disclosure_unavailable")
        #expect(outer.collapsed)
        #expect(logic.rows()!.map(\.name) == ["A", "Sub 1"])
    }

    @Test("STACK-5: cancellation while the selection moves stops the Track menu press")
    func cancelledCreateSendsNothing() async throws {
        let logic = FakeLogic(["A", "B"])
        logic.cancelAfterSelect = true
        let result = await Task { TrackStackEngine.create(logic, kind: .folder, indices: [0, 1]) }.value
        let body = Self.json(result)
        #expect(body["reason"] as? String == "create_sheet_not_shown")
        #expect(!logic.log.contains { $0.hasPrefix("create") })
        #expect(logic.rows()!.map(\.name) == ["A", "B"])
    }

    // Exercise the AX adapter itself. The engine's Bool means "sent", not AX's reply.
    @Test func failedPressAnswersStillOpenCreateAndFlatten() throws {
        let b = FakeAXRuntimeBuilder(), logic = FakeLogic(["A", "B"])
        let app = b.element(1), window = b.element(2), bar = b.element(3), track = b.element(4)
        let open = b.element(5), sheet = b.element(6), create = b.element(7), flatten = b.element(8)
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setAttribute(app, kAXMenuBarAttribute as String, bar)
        b.setChildren(bar, [track])
        b.setChildren(track, [open, flatten])
        b.setAttribute(track, kAXTitleAttribute as String, AXLocalePolicy.trackMenuBar.canonical)
        b.setAttribute(open, kAXTitleAttribute as String, AXLocalePolicy.createTrackStackMenuItem.canonical)
        b.setAttribute(flatten, kAXTitleAttribute as String, AXLocalePolicy.flattenStackMenuItem.canonical)
        for item in [open, flatten] { b.setAttribute(item, kAXEnabledAttribute as String, true) }
        b.setRole(sheet, kAXSheetRole as String)
        b.setRole(window, kAXWindowRole as String)
        b.setAttribute(window, kAXModalAttribute as String, false)
        b.setAttribute(window, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
        b.setChildren(window, [])
        let folder = b.element(9), summing = b.element(10)
        for (radio, label) in [(folder, AXLocalePolicy.folderStackRadio), (summing, AXLocalePolicy.summingStackRadio)] {
            b.setRole(radio, kAXRadioButtonRole as String)
            b.setAttribute(radio, kAXTitleAttribute as String, label.canonical)
        }
        b.setChildren(sheet, [create, folder, summing])
        b.setRole(create, kAXButtonRole as String)
        b.setAttribute(create, kAXTitleAttribute as String, AXLocalePolicy.createButton.canonical)
        let runtime = b.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { el, action in
            guard action == kAXPressAction as String else { return false }
            if el == open, logic.pressCreateTrackStack() { b.setChildren(window, [sheet]) }
            if el == create, logic.pressSheetCreate() { b.setChildren(window, []) }
            if el == flatten { _ = logic.pressFlattenStack() }
            return false
        })
        let watch = try #require(AccessibilityChannel.PanelWatch(owner: window, runtime: runtime, kind: .stack))
        let surface = AXTrackStackSurface(runtime: runtime, watch: watch)
        try #require(logic.select(rows: [0, 1]))
        try #require(surface.pressCreateTrackStack())
        #expect(surface.sheetIsOpen())
        try #require(logic.chooseInSheet(.folder))
        try #require(surface.pressSheetCreate())
        #expect(!surface.sheetIsOpen())
        try #require(logic.toggleDisclosure(row: 0, restoring: nil))
        #expect(logic.visible.map(\.name) == ["Sub 1", "A", "B"])
        try #require(logic.select(rows: [0]))
        #expect(surface.pressFlattenStack())
        #expect(logic.visible.map(\.name) == ["A", "B"])
        #expect(b.allActionCalls.map { $0.elementID } == [open, create, flatten].map { b.elementID($0) })
    }

    @Test("STACK-5: the actuation seam refuses a write once the task was cancelled during lookup")
    func seamRefusesAfterCancelledLookup() async {
        let wrote = await Task { () -> Bool in
            var pressed = false
            withUnsafeCurrentTask { $0?.cancel() }   // cancelled while the element was being looked up
            _ = AXTrackStackSurface.actuate { pressed = true; return true }
            return pressed
        }.value
        #expect(!wrote)
        var pressed = false
        #expect(AXTrackStackSurface.actuate { pressed = true; return true })
        #expect(pressed)
    }

    @Test("STACK-2: a stack header showing no channel controls has no kind, so flatten is refused")
    func zeroControlHeaderRefused() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .summing, indices: [0, 1])
        logic.zeroControls = "Sum 1"
        logic.log.removeAll()
        let body = Self.json(TrackStackEngine.flatten(logic, index: 0))
        #expect(body["reason"] as? String == "stack_kind_unreadable")
        #expect(logic.log.isEmpty)
    }

    @Test("STACK-3: a press that does nothing is not pressed again, and nothing is reported changed")
    func noSecondPress() throws {
        let logic = FakeLogic(["A", "B"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])
        logic.toggles = 0
        logic.noEffectOnce = "Sub 1"
        let body = Self.json(TrackStackEngine.read(logic))
        #expect(body["reason"] as? String == "stack_disclosure_no_effect")
        #expect(logic.toggles == 1)
        #expect(!(try #require(body["write_attempted"] as? Bool)))
    }

    @Test("REPAIR-1: an unread member role or a cancellation after opening still closes the stack")
    func ownedDisclosureRestored() async throws {
        let logic = FakeLogic(["A"])
        let outer = FakeLogic.Node("Sub 1", kind: .folder); outer.collapsed = true
        logic.add(outer, to: logic.root); logic.add(FakeLogic.Node("M"), to: outer)
        logic.unreadControls = "M"
        let read = Self.json(TrackStackEngine.read(logic))
        #expect(read["state"] as? String == "A")
        #expect(outer.collapsed)
        let inner = FakeLogic.Node("Sub 2", kind: .folder); inner.collapsed = true
        logic.add(inner, to: outer); logic.add(FakeLogic.Node("N"), to: inner)
        logic.cancelAfterOpen = true
        let result = await Task { TrackStackEngine.read(logic) }.value
        let body = Self.json(result)
        #expect(body["reason"] as? String == "stack_disclosure_unavailable")
        #expect(outer.collapsed)
        #expect(inner.collapsed)
    }

    /// de-DE Logic 13.0 (7801), read live 2026-12-11 (bugs/1687 m5): the Track menu draws
    /// `Spurstapel erzeugen …` with U+0020, while Apple's row has U+00A0. Both must match.
    @Test func germanCreateTrackStackMatchesTheDrawnTitle() {
        #expect(AXLocalePolicy.createTrackStackMenuItem.matches("Spurstapel erzeugen \u{2026}"))
        #expect(AXLocalePolicy.createTrackStackMenuItem.matches("Spurstapel erzeugen\u{00A0}\u{2026}"))
    }

    /// de-DE Logic 13.0 (7801), read live 2026-12-11 (bugs/1687 m6): a summing stack's Mixer strip
    /// carries `AXButton` description `Spurstapel`, value `ein`.
    @Test func germanMixerTrackStackSwitchMatches() {
        #expect(AXLocalePolicy.mixerTrackStackSwitch.matches("Spurstapel"))
        #expect(AXLocalePolicy.mixerTrackStackSwitch.matches("Track Stack"))
    }
}

/// A project with more strips than the Mixer draws (Logic 13.0, 2026-12-23, 38 tracks): a strip that is not drawn
/// is described by numbers, its Name field holds the name, and a press on Track Stack makes Logic build the strips anew.
@Suite struct Issue1687UndrawnStripTests {
    private final class Logic: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let app: AXUIElement, window: AXUIElement, rail: AXUIElement, mixer: AXUIElement
        var closed: Set<String>
        let stacks = [("Vocals", ["Lead", "Double"]), ("Drums", ["Kick"])]
        var presses: [String] = []
        /// So many readings of the Mixer after a press find strips whose names do not read yet.
        var unnamedReadings = 0
        private var switches: [Int: String] = [:]
        private var nextID = 87_000

        init(closed: Set<String>) {
            self.closed = closed
            app = b.element(86_000); window = b.element(86_001); rail = b.element(86_002); mixer = b.element(86_003)
            b.setRole(rail, kAXGroupRole as String); b.setAttribute(rail, kAXDescriptionAttribute as String, "트랙 헤더")
            b.setRole(mixer, kAXLayoutAreaRole as String); b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
            b.setRole(window, kAXWindowRole as String); b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Stacks.logicx")
            b.setChildren(window, [rail, mixer])
            b.setAttribute(app, kAXMainWindowAttribute as String, window); b.setAttribute(app, kAXWindowsAttribute as String, [window])
            build(named: true)
        }
        func make(_ role: String, _ description: String? = nil, value: Any? = nil) -> AXUIElement {
            nextID += 1
            let element = b.element(nextID); b.setRole(element, role)
            if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
            if let value { b.setAttribute(element, kAXValueAttribute as String, value) }
            return element
        }
        func build(named: Bool) {
            var headers: [AXUIElement] = [], strips: [AXUIElement] = []
            for (stack, members) in stacks {
                for name in [stack] + (closed.contains(stack) ? [] : members) {
                    let number = headers.count + 1, isStack = name == stack
                    let header = make(kAXLayoutItemRole as String, "\(number)개의 ‘\(name)’ 트랙")
                    b.setAttribute(header, kAXSelectedAttribute as String, false)
                    b.setChildren(header, (isStack ? [make(kAXDisclosureTriangleRole as String, value: closed.contains(stack) ? 0 : 1)] : [])
                        + [make(kAXTextFieldRole as String, name)])
                    headers.append(header)
                    let strip = make(kAXLayoutItemRole as String, "\(100 + 4 * number) \(number) 4")
                    var parts = named ? [make(kAXTextFieldRole as String, "이름", value: name)] : []
                    if isStack {
                        let button = make(kAXButtonRole as String, "Track Stack")
                        switches[b.elementID(button)] = stack; parts.append(button)
                    }
                    b.setChildren(strip, parts); strips.append(strip)
                }
            }
            b.setChildren(rail, headers); b.setChildren(mixer, strips)
        }
        var runtime: AXLogicProElements.Runtime {
            b.makeLogicRuntime(appElement: app, childrenResultHandler: { [self] element in
                if unnamedReadings > 0, CFEqual(element, mixer) {
                    unnamedReadings -= 1
                    if unnamedReadings == 0 { build(named: true) }
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: { [self] element, _ in
                guard let stack = switches[b.elementID(element)] else { return false }
                presses.append(stack)
                if closed.remove(stack) == nil { closed.insert(stack) }
                unnamedReadings = 3; build(named: false)
                return true
            })
        }
    }

    @Test("read: strips described by numbers are known by their Name field, and every stack is put back")
    func undrawnStrips() async throws {
        let logic = Logic(closed: ["Drums"])
        let result = await AccessibilityChannel.trackStack(params: ["action": "read"], runtime: logic.runtime)
        let body = try #require(sharedJSONObject(result.message))
        #expect(body["state"] as? String == "A", "\(result.message)")
        let stacks = try #require(body["stacks"] as? [[String: Any]])
        #expect(stacks.map { $0["header"] as? String } == ["Vocals", "Drums"])
        #expect(stacks.map { $0["members"] as? [String] } == [["Lead", "Double"], ["Kick"]])
        #expect(logic.presses == ["Vocals", "Vocals", "Drums", "Drums"])
        #expect(logic.closed == ["Drums"])
    }

    @Test("the description names a strip only when its Name field does not read")
    func nameForComparison() {
        let logic = Logic(closed: [])
        let strip = logic.make(kAXLayoutItemRole as String, "188 30 4")
        logic.b.setChildren(strip, [logic.make(kAXTextFieldRole as String, "이름", value: "Violin 2")])
        #expect(AXPluginInstanceIdentity.nameForComparison(strip, runtime: logic.runtime.ax) == "Violin 2")
        logic.b.setChildren(strip, [])
        #expect(AXPluginInstanceIdentity.nameForComparison(strip, runtime: logic.runtime.ax) == "188 30 4")
    }
}
