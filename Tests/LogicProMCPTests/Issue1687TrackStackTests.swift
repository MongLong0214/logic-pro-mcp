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
            init(_ name: String, kind: TrackStackKind? = nil) { self.name = name; self.kind = kind }
        }
        let root = Node("root")
        var selected: Set<ObjectIdentifier> = []
        var sheet: TrackStackKind?? = nil   // .some(nil) open, nothing chosen
        var stackCounter = 0
        var createdName: String?
        var toggles = 0
        var failToggleOnRestore = false
        var createButtonWorks = true
        var createLeavesTheSheet = false // Create was pressed and nothing happened (#1991)
        var mixerSelects = true
        var unknownHeader: String?       // this row's stack-header status does not read
        var unreadMute: String?          // this row's mute does not read
        var refuseToggleOf: String?      // the Mixer switch of this stack is not found
        var cancelAfterSelect = false    // the request task is cancelled while the selection moves
        var cancelAfterOpen = false      // the request task is cancelled right after a stack opens
        var zeroControls: String?        // this stack header exposes no channel controls
        var unreadControls: String?      // a child role of this row does not read
        var noEffectOnce: String?        // the first press of this stack's switch does nothing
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
                row.controlsReadable = n.name != unreadControls
                return row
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
            v[row].collapsed.toggle(); return true
        }
        func select(rows: [Int]) -> Bool {
            guard mixerSelects, AXTrackStackSurface.actuate({ true }) else { return false }
            let v = visible
            selected = Set(rows.map { ObjectIdentifier(v[$0]) })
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
            let header = Node(createdName ?? (kind == .folder ? "Sub \(stackCounter)" : "Sum \(stackCounter)"), kind: kind)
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
            log.append("flattened \(header.name)")
            return true
        }
        func wait(_ seconds: Double, until check: () -> Bool) -> Bool { check() }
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

    @Test("STACK-1: create and flatten refuse names that occur twice, before any change")
    func ambiguousNamesRefused() throws {
        let logic = FakeLogic(["X", "B", "X"])
        let body = Self.json(TrackStackEngine.create(logic, kind: .folder, indices: [2, 1]))
        #expect(body["reason"] as? String == "ambiguous_track_names")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        let other = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(other, kind: .folder, indices: [0, 1])   // Sub 1 > A, B ; C
        other.node("C")!.name = "A"                                          // now A occurs twice
        other.log.removeAll()
        let flat = Self.json(TrackStackEngine.flatten(other, index: 0))
        #expect(flat["reason"] as? String == "ambiguous_track_names")
        #expect(other.log.isEmpty)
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
