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

    final class FakeLogic: TrackStackSurface {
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
        var toggles = 0
        var failToggleOnRestore = false
        var createButtonWorks = true
        var mixerSelects = true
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
                let controls = n.kind == .folder ? Issue1687TrackStackTests.folderControls : Issue1687TrackStackTests.ordinary
                return TrackStackRow(name: n.name, isStackHeader: n.kind != nil, collapsed: n.kind == nil ? nil : n.collapsed,
                                     checkBoxes: controls.0, sliders: controls.1,
                                     selected: selected.contains(ObjectIdentifier(n)), muted: n.muted)
            }
        }
        func toggleDisclosure(row: Int) -> Bool {
            let v = visible
            guard v.indices.contains(row), v[row].kind != nil else { return false }
            toggles += 1
            if failToggleOnRestore, toggles % 2 == 0 { return true }   // acknowledged, no effect
            v[row].collapsed.toggle(); return true
        }
        func select(rows: [Int]) -> Bool {
            guard mixerSelects else { return false }
            let v = visible
            selected = Set(rows.map { ObjectIdentifier(v[$0]) }); return true
        }
        func pressCreateTrackStack() -> Bool {
            guard !selected.isEmpty else { return false }
            sheet = .some(nil); log.append("create-menu"); return true
        }
        func chooseInSheet(_ kind: TrackStackKind) -> Bool { guard sheet != nil else { return false }; sheet = .some(kind); return true }
        func pressSheetCreate() -> Bool {
            guard createButtonWorks, case .some(.some(let kind)) = sheet else { return false }
            sheet = nil
            let chosen = visible.filter { selected.contains(ObjectIdentifier($0)) }
            guard let first = chosen.first, let parent = first.parent, let at = parent.children.firstIndex(where: { $0 === first }) else { return false }
            stackCounter += 1
            let header = Node(kind == .folder ? "Sub \(stackCounter)" : "Sum \(stackCounter)", kind: kind)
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
        switch result { case .success(let t), .error(let t): text = t }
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

    @Test("flatten and member changes on a summing stack are refused before any change")
    func summingRefused() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .summing, indices: [0, 1])
        logic.log.removeAll()
        for result in [TrackStackEngine.flatten(logic, index: 0),
                       TrackStackEngine.changeMembers(logic, stackIndex: 0, trackIndex: 3, adding: true),
                       TrackStackEngine.changeMembers(logic, stackIndex: 0, trackIndex: 1, adding: false)] {
            let body = Self.json(result)
            #expect(body["reason"] as? String == "summing_stack_preservation_unprovable")
            #expect(!(try #require(body["write_attempted"] as? Bool)))
        }
        #expect(logic.log.isEmpty)
        #expect(logic.rows()!.map(\.name) == ["Sum 1", "A", "B", "C"])
    }

    // MARK: Members

    @Test("add and remove a folder member: exact member set, new main track reported")
    func addRemove() throws {
        let logic = FakeLogic(["A", "B", "C"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0, 1])    // Sub 1 (collapsed) > A, B ; C
        let added = Self.json(TrackStackEngine.changeMembers(logic, stackIndex: 0, trackIndex: 1, adding: true))
        #expect(added["state"] as? String == "A")
        #expect(try #require(added["stack_recreated"] as? Bool))
        let stack = try #require(added["stack"] as? [String: Any])
        #expect(stack["members"] as? [String] == ["A", "B", "C"])
        #expect(stack["header"] as? String == "Sub 2")
        #expect((added["previous_stack"] as? [String: Any])?["header"] as? String == "Sub 1")
        // Sub 2 is collapsed: rows are Sub 2 only. Expand through read, then remove B (visible after expand).
        _ = logic.toggleDisclosure(row: 0)
        let removed = Self.json(TrackStackEngine.changeMembers(logic, stackIndex: 0, trackIndex: 2, adding: false))
        #expect(removed["state"] as? String == "A")
        #expect((removed["stack"] as? [String: Any])?["members"] as? [String] == ["A", "C"])
    }

    @Test("removing the last member dissolves the stack")
    func removeLast() throws {
        let logic = FakeLogic(["A", "B"])
        _ = TrackStackEngine.create(logic, kind: .summing, indices: [0])
        let logic2 = FakeLogic(["A", "B"])
        _ = TrackStackEngine.create(logic2, kind: .folder, indices: [0])
        _ = logic2.toggleDisclosure(row: 0)
        let body = Self.json(TrackStackEngine.changeMembers(logic2, stackIndex: 0, trackIndex: 1, adding: false))
        #expect(body["state"] as? String == "A")
        #expect(try #require(body["stack_dissolved"] as? Bool))
        #expect(logic2.rows()!.map(\.name) == ["A", "B"])
    }

    @Test("a member of another stack cannot be added; a failure after flatten reports the flattened state")
    func addFromOtherStackAndPartway() throws {
        let logic = FakeLogic(["A", "B", "C", "D"])
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [2, 3])   // A, B, Sub 1 > C, D
        _ = logic.toggleDisclosure(row: 2)
        _ = TrackStackEngine.create(logic, kind: .folder, indices: [0])      // Sub 2 > A ; B ; Sub 1 > C, D
        _ = logic.toggleDisclosure(row: 0)
        // rows: Sub 2, A, B, Sub 1, C, D -- C belongs to Sub 1
        let other = Self.json(TrackStackEngine.changeMembers(logic, stackIndex: 0, trackIndex: 4, adding: true))
        #expect(other["reason"] as? String == "track_in_another_stack")
        #expect(!(try #require(other["write_attempted"] as? Bool)))
        logic.createButtonWorks = false
        let partway = Self.json(TrackStackEngine.changeMembers(logic, stackIndex: 0, trackIndex: 2, adding: true))
        #expect(try #require(partway["stack_flattened"] as? Bool))
        #expect(!(try #require(partway["stack_recreated"] as? Bool)))
        #expect(partway["residual_state"] != nil)
        #expect(logic.rows()!.map(\.name).prefix(2) == ["A", "B"])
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
