@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1618 review round 1: the trailing-row append, the editor cleanup and the chain readback of
/// `insert_plugin`, driven through `defaultInsertPlugin` with AX fakes. Frames follow the Logic 13.0
/// (ko) reading: full rows 20 px high, the trailing Audio Plug-in button 11 px, directly below.
@Suite("#1618 insert review", .serialized)
struct Issue1618InsertReviewTests {
    enum Row {
        case occupied(String)
        case unreadable
        case empty
        case trailing(CGFloat)  // a short labelled button of this height, directly below the rows
    }

    private final class Fixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let strip: AXUIElement
        let strip2: AXUIElement
        let mixer: AXUIElement
        let runtime: AXLogicProElements.Runtime
        private var nextID = 5000
        private(set) var lastSlot: AXUIElement?
        private var rowElements: [AXUIElement] = []
        let siblingNameReads = MutableBox(0)

        init(rows: [Row], host: (String, String)? = ("13.0", "7801"), secondStripNamed: String? = nil) {
            let app = b.element(900), window = b.element(901)
            mixer = b.element(902)
            strip = b.element(903)
            strip2 = b.element(904)
            b.setAttribute(app, kAXMainWindowAttribute as String, window)
            b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/InsertReview.logicx")
            b.setChildren(window, [mixer])
            b.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
            b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
            var strips = [strip]
            for el in [strip, strip2] {
                b.setAttribute(el, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            }
            b.setAttribute(strip, kAXDescriptionAttribute as String, "Audio 1")
            if let secondStripNamed {
                b.setAttribute(strip2, kAXDescriptionAttribute as String, secondStripNamed)
                let siblingName = b.element(905)
                b.setRole(siblingName, kAXTextFieldRole as String)
                b.setAttribute(siblingName, kAXDescriptionAttribute as String, "Name")
                b.setAttribute(siblingName, kAXValueAttribute as String, secondStripNamed)
                b.setChildren(strip2, [siblingName])
                strips.append(strip2)
            }
            b.setChildren(mixer, strips)
            addPluginTrackAssociation(b, window: window, strip: strip, name: "Audio 1")
            b.setAttribute(app, kAXWindowsAttribute as String, [window])
            let reads = siblingNameReads, siblingName = b.element(905)
            let base = b.makeLogicRuntime(appElement: app, attributeValueHandler: { element, attribute in
                if CFEqual(element, siblingName), attribute == kAXValueAttribute as String { reads.value += 1 }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
            runtime = AXLogicProElements.Runtime(
                logicProPID: { 4242 }, ax: base.ax,
                observeHost: { _ in host.map { .init(logicVersion: $0.0, logicBuild: $0.1) } })
            set(rows)
        }

        func set(_ rows: [Row]) {
            var children: [AXUIElement] = []
            var y: CGFloat = 100
            for row in rows {
                nextID += 10
                let slot = b.element(nextID)
                var height: CGFloat = 20
                switch row {
                case .occupied(let name):
                    occupiedGroup(slot, name: name)
                case .unreadable:
                    occupiedGroup(slot, name: nil)
                case .empty:
                    emptyButton(slot)
                case .trailing(let h):
                    emptyButton(slot)
                    height = h
                }
                b.setAttribute(slot, kAXPositionAttribute as String, axPoint(100, y))
                b.setAttribute(slot, kAXSizeAttribute as String, axSize(58, height))
                y += height + 1
                children.append(slot)
                lastSlot = slot
            }
            b.setChildren(strip, [b.element(800_002)] + children)
            rowElements = children
        }

        /// Another element with the same name and the same rows takes ordinal 0; the strip list changes.
        func replaceTargetWithSecondStrip() {
            b.setAttribute(strip2, kAXDescriptionAttribute as String, "Audio 1")
            b.setChildren(strip2, rowElements)
            b.setChildren(mixer, [strip2])
        }

        /// #1618, measured on Logic 13.0: Logic rebuilds the receiving strip in place. A new element at
        /// the same ordinal with the given name, the same rows and input; the other strips are unchanged.
        func rebuildTarget(named name: String = "Audio 1") {
            let rebuilt = b.element(906)
            b.setAttribute(rebuilt, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setAttribute(rebuilt, kAXDescriptionAttribute as String, name)
            let field = b.element(907)
            b.setRole(field, kAXTextFieldRole as String)
            b.setAttribute(field, kAXDescriptionAttribute as String, "Name")
            b.setAttribute(field, kAXValueAttribute as String, name)
            b.setChildren(rebuilt, [field, b.element(991)] + rowElements)
            b.setChildren(mixer, [rebuilt, strip2])
        }

        /// The same rows with a distant gap before the last one.
        func setDistantTrailing(_ rows: [Row]) {
            set(rows)
            if let last = lastSlot {
                b.setAttribute(last, kAXPositionAttribute as String, axPoint(100, 400))
            }
        }

        func input(_ label: String, peer: Bool = false, identified: Bool = true) {
            let button = b.element(peer ? 992 : 991)
            b.setButton(button, description: label, help: identified ? "Input slot" : nil, x: 100, y: 60, width: 58, height: 20)
            if peer {
                b.setChildren(strip2, [b.element(905), button])
            } else {
                b.setChildren(strip, [b.element(800_002), button] + rowElements)
            }
        }

        private func occupiedGroup(_ slot: AXUIElement, name: String?) {
            let bypass = b.element(nextID + 1), open = b.element(nextID + 2), list = b.element(nextID + 3)
            b.setAttribute(slot, kAXRoleAttribute as String, kAXGroupRole as String)
            if let name { b.setAttribute(slot, kAXDescriptionAttribute as String, name) }
            b.setChildren(slot, [bypass, open, list])
            // The slot's plug-in menu control: the only child that offers AXShowMenu.
            b.setAttribute(list, kAXRoleAttribute as String, kAXButtonRole as String)
            b.setAttribute(list, kAXDescriptionAttribute as String, "List")
            b.setActionNames(list, [kAXPressAction as String, kAXShowMenuAction as String])
            b.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            b.setAttribute(bypass, kAXDescriptionAttribute as String, "Bypass")
            b.setAttribute(bypass, kAXValueAttribute as String, 0)
            b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
            b.setAttribute(open, kAXDescriptionAttribute as String, "Open")
        }

        private func emptyButton(_ slot: AXUIElement) {
            b.setAttribute(slot, kAXRoleAttribute as String, kAXButtonRole as String)
            b.setAttribute(slot, kAXDescriptionAttribute as String, "Audio Plugin")
            b.setAttribute(slot, kAXHelpAttribute as String, "Audio effect slot. Insert an audio effect.")
        }
    }

    final class Undos: @unchecked Sendable { var count = 0 }

    private func run(
        _ f: Fixture, plugin: String, slot: String? = nil,
        pressing after: [Row], undos: Undos = Undos(),
        beforePress: @escaping () -> Void = {}
    ) async -> [String: Any] {
        var params = ["track": "0", "plugin_name": plugin]
        if let slot { params["slot"] = slot }
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: params, runtime: f.runtime,
            selectPlugin: { _, _, _, _ in f.set(after); return .selected(.pressed(leaf: "Mono")) },
            rollback: { _ in undos.count += 1; return .pressed }, readbackTimeoutMs: 50, beforePress: beforePress)
        return (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
    }

    @Test func issue1618ReceiverChangesAtMenuLeaf() async throws {
        let f = Fixture(rows: [.empty])
        f.input("Bus 1")
        let b = f.b, app = b.element(900)
        let path = try #require(AccessibilityChannel.pluginInsertSpec(named: "ChromaVerb")?.menuPaths
            .first { $0.count > 2 })
        let category = try #require(AccessibilityChannel.pluginInsertSpec(named: "Compressor")?.menuPaths
            .first { $0.count > 2 }?.first)
        func item(_ id: Int, _ title: String) -> AXUIElement {
            let element = b.element(id)
            b.setRole(element, kAXMenuItemRole as String)
            b.setAttribute(element, kAXTitleAttribute as String, title)
            return element
        }
        var menu = b.element(8100)
        let slotID = b.elementID(try #require(f.lastSlot))
        b.setChildren(app, [b.element(901)])
        for (index, title) in path.enumerated() {
            let segment = item(8200 + index, title)
            b.setRole(menu, kAXMenuRole as String)
            b.setChildren(menu, index == 0
                ? [segment, item(8300, category), item(8301, "Utility"), item(8302, "Audio Units")]
                : [segment])
            menu = b.element(8101 + index)
            if index + 1 < path.count { b.setChildren(segment, [menu]) }
        }
        let leaf = b.element(8199 + path.count)
        let base = b.makeLogicRuntime(appElement: app, attributeValueHandler: { element, key in
            if CFEqual(element, leaf), key == kAXTitleAttribute as String { f.input("Bus 2") }
            return nil
        }, setAttributeHandler: nil, performActionHandler: { element, action in
            guard b.elementID(element) == slotID, action == (kAXPressAction as String) else { return false }
            b.setChildren(b.element(900), [b.element(901), b.element(8100)])
            return true
        })
        let runtime = AXLogicProElements.Runtime(
            logicProPID: { 4242 }, ax: base.ax, onScreenWindowList: { [] },
            observeHost: f.runtime.observeHost)
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: ["track": "0", "plugin_name": "ChromaVerb", "expected_input_bus": "1"],
            runtime: runtime, rollback: { _ in .refused("test") }, readbackTimeoutMs: 10)
        let body = try #require(sharedJSONObject(result.message))
        #expect(body["state"] as? String == "C")
        #expect(body["menu_failure"] as? String == "receiver_unverified")
        #expect(b.allActionCalls.count == 1)
        #expect(b.allActionCalls.first?.elementID == slotID)
        #expect(b.allActionCalls.first?.action == (kAXPressAction as String))
    }

    @Test(arguments: ["new", "reuse", "wrong", "duplicate", "missing", "unreadablePeer", "changed", "lost", "replacement",
                      "rebuilt", "rebuiltRenamed", "rebuiltBeforePress"])
    func issue1618Receiver(_ scenario: String) async throws {
        let existing: [Row] = scenario == "reuse" ? [.occupied("Gain")] : []
        let f = Fixture(rows: existing + [.empty], secondStripNamed: "Source")
        let input = scenario == "reuse" ? "버스 1" : "Bus 1"
        if scenario != "missing" { f.input(scenario == "wrong" ? "Bus 2" : input) }
        if scenario == "unreadablePeer" { f.input("Bus 1", peer: true, identified: false) }
        if scenario == "duplicate" { f.input("Bus 1", peer: true) }
        let undos = Undos()
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: ["track": "0", "plugin_name": "ChromaVerb", "expected_input_bus": "1"],
            runtime: f.runtime, selectPlugin: { _, _, _, _ in
                f.set(existing + [.occupied("ChromaVerb")])
                f.input(scenario == "lost" ? "Bus 2" : input)
                if scenario == "replacement" { f.replaceTargetWithSecondStrip() }
                if scenario == "rebuilt" { f.rebuildTarget() }
                if scenario == "rebuiltRenamed" { f.rebuildTarget(named: "Audio 2") }
                return .selected(.pressed(leaf: "Stereo"))
            }, rollback: { _ in undos.count += 1; return .pressed }, readbackTimeoutMs: 10,
            beforePress: {
                if scenario == "changed" { f.input("Bus 2") }
                if scenario == "rebuiltBeforePress" { f.rebuildTarget() }
            })
        let body = try #require(sharedJSONObject(result.message))
        #expect(undos.count == 0)
        switch scenario {
        case "new", "reuse", "rebuilt":
            #expect(body["state"] as? String == "A")
            #expect(body["observed_input_bus"] as? Int == 1)
            #expect(body["slot"] as? Int == existing.count)
            #expect(body["observed_plugin_name"] as? String == "ChromaVerb")
            #expect(try flag(body, "preexisting_slots_unchanged"))
        case "lost", "replacement", "rebuiltRenamed":
            #expect(body["state"] as? String == "B")
            #expect(body["inverse"] == nil)
            #expect(!(try flag(body, "rollback_attempted")))
        default:
            #expect(body["state"] as? String == "C")
            #expect(!(try flag(body, "write_attempted")))
            #expect(f.b.actionCalls.isEmpty)
        }
    }

    private func flag(_ json: [String: Any], _ key: String) throws -> Bool {
        try #require(json[key] as? Bool)
    }

    private let three: [Row] = [.occupied("Channel EQ"), .occupied("DeEsser 2"), .occupied("Compressor")]
    private var threeAndFour: [Row] { three + [.occupied("ChromaVerb")] }

    @Test func trailingRowIsTheNextSlotOnTheMeasuredHost() async {
        let f = Fixture(rows: three + [.trailing(11)])
        let r = await run(f, plugin: "ChromaVerb", pressing: threeAndFour)
        #expect(r["state"] as? String == "A")
        #expect(r["slot"] as? Int == 3)
    }

    @Test func olderLogicNineLabelledButtonIsRefusedBeforeAnyPress() async {
        let f = Fixture(rows: [.occupied("Channel EQ"), .trailing(9)], host: ("12.3.1", "6674"))
        let r = await run(f, plugin: "Gain", pressing: [.occupied("Channel EQ"), .occupied("Gain")])
        #expect(((r["hint"] as? String) ?? "").contains("no_free_slot"))
        #expect(f.b.actionCalls.isEmpty)
        let g = Fixture(rows: three + [.trailing(9)])
        let s = await run(g, plugin: "ChromaVerb", pressing: threeAndFour)
        #expect(((s["hint"] as? String) ?? "").contains("no_free_slot"))
        #expect(g.b.actionCalls.isEmpty)
    }

    @Test func anUnmeasuredLogic13BuildIsRefusedVisiblyBeforeAnyPress() async {
        let f = Fixture(rows: three + [.trailing(11)], host: ("13.0.1", "7900"))
        let r = await run(f, plugin: "ChromaVerb", pressing: threeAndFour)
        #expect(r["trailing_row_unmeasured_build"] as? String == "7900")
        #expect(((r["hint"] as? String) ?? "").contains("unmeasured"))
        #expect(f.b.actionCalls.isEmpty)
    }

    @Test func unreadableHostTakesTheOrdinaryPath() async {
        let f = Fixture(rows: three + [.trailing(11)], host: nil)
        let r = await run(f, plugin: "ChromaVerb", pressing: threeAndFour)
        #expect(((r["hint"] as? String) ?? "").contains("no_free_slot"))
        #expect(f.b.actionCalls.isEmpty)
    }

    @Test func aDistantButtonIsNotTheNextSlot() async {
        let f = Fixture(rows: three + [.trailing(11)])
        f.setDistantTrailing(three + [.trailing(11)])
        let r = await run(f, plugin: "ChromaVerb", pressing: threeAndFour)
        #expect(((r["hint"] as? String) ?? "").contains("no_free_slot"))
        #expect(f.b.actionCalls.isEmpty)
    }

    @Test func aCensusChangedBetweenReadAndPressRefusesWithoutPressing() async throws {
        let f = Fixture(rows: three + [.trailing(11)])
        let r = await run(f, plugin: "ChromaVerb", pressing: threeAndFour,
                          beforePress: { f.set(self.three + [.empty, .trailing(11)]) })
        #expect(try flag(r, "append_target_changed"))
        #expect(try !flag(r, "write_attempted"))
        #expect(f.b.actionCalls.isEmpty)
    }

    @Test func aMismatchedReadBackNeverRunsEditorCleanup() async {
        let f = Fixture(rows: [.occupied("Channel EQ"), .empty, .empty])
        let r = await run(f, plugin: "Gain", pressing: [.occupied("Channel EQ"), .occupied("Compressor"), .empty])
        #expect(r["state"] as? String == "B")
        #expect(r["post_insert_editor_cleanup_observed"] == nil)
        #expect(r["post_insert_editor_windows_opened"] == nil)
    }

    @Test func aVerifiedInsertBesideAnotherStripReadsItsNameAndLeavesNoEditor() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .empty], secondStripNamed: "Audio 2")
        let r = await run(f, plugin: "Gain", pressing: [.occupied("Channel EQ"), .occupied("Gain")])
        #expect(r["state"] as? String == "A")
        #expect((r["inverse"] as? [String: Any])?["command"] as? String == "remove_plugin")
        #expect(f.siblingNameReads.value > 0)
        #expect(r["post_insert_editor_windows_opened"] as? Int == 0)
        #expect(r["post_insert_editor_cleanup_reason"] == nil)
    }

    @Test func aDifferentStripWithTheSameNameAtTheOrdinalLeavesTheEditorOpen() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .empty], secondStripNamed: "Audio 2")
        let after: [Row] = [.occupied("Channel EQ"), .occupied("Gain")]
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: ["track": "0", "plugin_name": "Gain"], runtime: f.runtime,
            selectPlugin: { _, _, _, _ in f.set(after); f.replaceTargetWithSecondStrip(); return .selected(.pressed(leaf: "Mono")) },
            rollback: { _ in .pressed }, readbackTimeoutMs: 50, beforePress: {})
        let r = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
        #expect(r["state"] as? String == "B")
        let targetNotStable = try #require(r["target_not_stable"] as? Bool)
        #expect(targetNotStable)
        #expect(r["post_insert_editor_close_attempts"] == nil)
        // #1618 review: no executable inverse for a strip that is no longer the one pressed.
        #expect(r["inverse"] == nil)
    }

    @Test func aWrongPluginAtTheTargetWithANoOpUndoIsNotARestoredChain() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .empty, .empty])
        let undos = Undos()
        let r = await run(f, plugin: "Gain", slot: "1",
                          pressing: [.occupied("Channel EQ"), .occupied("Compressor"), .empty], undos: undos)
        #expect(r["state"] as? String == "B")
        #expect(undos.count == 1)
        #expect(try !flag(r, "rollback_succeeded"))  // the posted undo did not change the fake
        #expect((r["left_on_strip"] as? [Any])?.compactMap { $0 as? String } == ["Channel EQ", "Compressor"])
    }

    @Test func aMountAtAnotherSlotPostsNoUndo() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .empty, .empty, .empty])
        let undos = Undos()
        let r = await run(f, plugin: "Gain", slot: "3",
                          pressing: [.occupied("Channel EQ"), .occupied("Gain"), .empty, .empty], undos: undos)
        #expect(r["state"] as? String == "B")
        #expect(undos.count == 0)
        #expect(r["rollback_not_attempted_reason"] as? String == "unexpected_chain_change")
        #expect(f.b.actionCalls.count == 1)
    }

    @Test func anExtraRowBesideTheRequestedInsertIsNotUndone() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .empty])
        let undos = Undos()
        let r = await run(f, plugin: "Gain",
                          pressing: [.occupied("Channel EQ"), .occupied("Gain"), .occupied("Compressor")], undos: undos)
        #expect(r["state"] as? String == "B")
        #expect(undos.count == 0)
        #expect(r["chain_change_reason"] as? String == "unexpected_chain_change")
        #expect(f.b.actionCalls.count == 1)
    }

    @Test func anAppendThatAlsoProducedAnExtraRowIsNotStateAAndNotUndone() async throws {
        let f = Fixture(rows: three + [.trailing(11)])
        let undos = Undos()
        let r = await run(f, plugin: "Gain", pressing: three + [.occupied("Gain"), .occupied("Compressor")], undos: undos)
        #expect(r["state"] as? String == "B")
        #expect(undos.count == 0)
        #expect(f.b.actionCalls.count == 1)
    }

    @Test func anUnreadableRowInTheSnapshotsPostsNoUndo() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .unreadable, .empty])
        let undos = Undos()
        let r = await run(f, plugin: "Gain",
                          pressing: [.occupied("Channel EQ"), .unreadable, .empty], undos: undos)
        let safeToRetry = try #require(r["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(r["state"] as? String == "B")
        #expect(undos.count == 0)
        #expect(r["chain_change_reason"] as? String == "chain_unreadable")
        let g = Fixture(rows: [.occupied("Channel EQ"), .unreadable, .empty])
        let s = await run(g, plugin: "Gain", pressing: [.occupied("Channel EQ"), .empty, .occupied("Gain")], undos: undos)
        #expect(s["state"] as? String == "B")
        #expect(undos.count == 0)
        #expect(s["preexisting_slots_unchanged"] is NSNull)
    }

    @Test func aNoChangeReadbackPostsNoUndo() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .empty])
        let r = await run(f, plugin: "Gain", pressing: [.occupied("Channel EQ"), .empty])
        #expect(r["state"] as? String == "B")
        #expect(try !flag(r, "rollback_attempted"))
    }

    // MARK: remove_plugin, the inverse of insert_plugin

    private func remove(
        _ f: Fixture, slot: Int, expected: String, pressing after: [Row]?, menuOpens: Bool = true
    ) async -> [String: Any] {
        let result = await AccessibilityChannel.defaultRemovePlugin(
            params: ["track": "0", "slot": String(slot), "plugin_name": expected], runtime: f.runtime,
            openMenu: { _, _ in menuOpens },
            pressNoPlugin: { _, _ in
                guard let after else { return false }
                f.set(after); return true
            },
            readbackTimeoutMs: 50)
        return (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
    }

    @Test(arguments: [false, true])
    func removalAcrossRedraw(peerChanged: Bool) async throws {
        let f = Fixture(rows: [.occupied("Gain")], secondStripNamed: "Source")
        let result = await AccessibilityChannel.defaultRemovePlugin(
            params: ["track": "0", "slot": "0", "plugin_name": "Gain"], runtime: f.runtime,
            openMenu: { _, _ in true }, pressNoPlugin: { _, _ in
                f.set([.empty])
                if peerChanged { f.input("Bus 2", peer: true) }
                let first = f.b.element(941), second = f.b.element(942)
                for (old, fresh) in [(f.strip, first), (f.strip2, second)] {
                    f.b.setRole(fresh, kAXLayoutItemRole as String)
                    f.b.setAttribute(fresh, kAXDescriptionAttribute as String, CFEqual(old, f.strip) ? "Audio 1" : "Source")
                    f.b.setChildren(fresh, f.b.makeAXRuntime().children(old))
                }
                f.b.setChildren(f.mixer, [first, second])
                return true
            }, readbackTimeoutMs: 20)
        let answer = try #require(sharedJSONObject(result.message))
        #expect(answer["state"] as? String == (peerChanged ? "B" : "A"), "\(answer)")
    }

    /// 13.0.1, 12-29: with three plug-ins left Logic shows three full rows and the clipped one below them.
    @Test(arguments: [true, false])
    func removingTheLastPluginEndsAtTheClippedRow(_ shown: Bool) async throws {
        let f = Fixture(rows: three + [.occupied("Gain"), .trailing(11)], host: ("13.0.1", "7801.111.1"))
        let r = await remove(f, slot: 3, expected: "Gain", pressing: three + (shown ? [.trailing(11)] : []))
        #expect(r["state"] as? String == (shown ? "A" : "B"), "\(r)")
        let unchanged = try #require(r["preexisting_slots_unchanged"] as? Bool)
        if shown { #expect(unchanged) } else { #expect(!unchanged) }
    }

    @Test func removeEmptiesTheNamedSlotAndPublishesTheInsertAsItsInverse() async throws {
        let f = Fixture(rows: three + [.empty])
        let r = await remove(f, slot: 1, expected: "DeEsser 2",
                             pressing: [.occupied("Channel EQ"), .empty, .occupied("Compressor"), .empty])
        #expect(r["state"] as? String == "A")
        #expect(r["removed_plugin_name"] as? String == "DeEsser 2")
        let inverse = try #require(r["inverse"] as? [String: Any])
        #expect(inverse["command"] as? String == "insert_plugin")
        let params = try #require(inverse["params"] as? [String: Any])
        #expect(params["slot"] as? Int == 1)
        #expect(params["plugin_name"] as? String == "DeEsser 2")
    }

    @Test func removeMatchesAStockPluginByItsMeasuredSlotName() async {
        let f = Fixture(rows: [.occupied("PitchCor"), .empty])
        let r = await remove(f, slot: 0, expected: "Pitch Correction", pressing: [.empty])
        #expect(r["state"] as? String == "A")
    }

    @Test func removeRefusesAnotherPluginAnEmptySlotAndAnUnreadableOneBeforeAnyPress() async throws {
        for (rows, slot, expected) in [
            (three, 1, "Compressor"), (three + [.empty], 3, "Gain"),
            ([Row.occupied("Channel EQ"), .unreadable], 1, "Gain"),
        ] as [([Row], Int, String)] {
            let f = Fixture(rows: rows)
            let r = await remove(f, slot: slot, expected: expected, pressing: [.empty])
            #expect(r["state"] as? String == "C")
            let attempted = try #require(r["write_attempted"] as? Bool)
            #expect(!attempted)
            #expect(f.b.actionCalls.isEmpty)
        }
    }

    @Test func aChainThatMovedUpIsNotAVerifiedRemove() async {
        let f = Fixture(rows: three + [.empty])
        let r = await remove(f, slot: 0, expected: "Channel EQ",
                             pressing: [.occupied("DeEsser 2"), .occupied("Compressor"), .empty])
        #expect(r["state"] as? String == "B")
        #expect(r["chain_change_reason"] as? String == "unexpected_chain_change")
    }

    @Test func aShowMenuThatReportsFailureStillReachesTheOpenMenu() async {
        // Measured live, Logic 13.0 (7801) ko: AXShowMenu reported failure with the menu open.
        let f = Fixture(rows: three + [.empty])
        let r = await remove(f, slot: 2, expected: "Compressor",
                             pressing: [.occupied("Channel EQ"), .occupied("DeEsser 2"), .empty, .empty],
                             menuOpens: false)
        #expect(r["state"] as? String == "A")
    }

    @Test func aMenuWithoutNoPluginIsRefused() async {
        let f = Fixture(rows: three)
        let r = await remove(f, slot: 0, expected: "Channel EQ", pressing: nil)
        #expect(r["state"] as? String == "C")
        #expect(r["menu_failure"] as? String == "no_plugin_item_not_found")
    }

    @Test func theNoPluginItemIsMatchedInEveryShippedLanguage() throws {
        let b = FakeAXRuntimeBuilder()
        let runtime = b.makeAXRuntime()
        for title in ["No Plug-in", "플러그인 없음", "Kein Plug-in", "沒有外掛模組"] {
            let menu = b.element(7000), noPlugin = b.element(7001), other = b.element(7002)
            b.setChildren(menu, [noPlugin, other])
            for (item, text) in [(noPlugin, title), (other, "Channel EQ")] {
                b.setAttribute(item, kAXRoleAttribute as String, kAXMenuItemRole as String)
                b.setAttribute(item, kAXTitleAttribute as String, text)
            }
            let found = try #require(AccessibilityChannel.noPluginMenuItem(in: menu, runtime: runtime))
            #expect(CFEqual(found, noPlugin))
        }
    }

    @Test func aVerifiedInsertPublishesRemoveAsItsInverse() async throws {
        let f = Fixture(rows: three + [.trailing(11)])
        let r = await run(f, plugin: "ChromaVerb", pressing: threeAndFour)
        let inverse = try #require(r["inverse"] as? [String: Any])
        #expect(inverse["command"] as? String == "remove_plugin")
        #expect((inverse["params"] as? [String: Any])?["slot"] as? Int == 3)
    }

    // MARK: review round 1 (1618-CHAIN, 1618-MENU)

    @Test func aRowThatVanishedFromTheReadbackIsNotAVerifiedEmptySlot() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .occupied("Compressor")])
        let r = await remove(f, slot: 1, expected: "Compressor", pressing: [.occupied("Channel EQ")])
        let safeToRetry = try #require(r["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(r["state"] as? String == "B")
        let g = Fixture(rows: [.occupied("Channel EQ"), .occupied("Compressor")])
        let s = await remove(g, slot: 0, expected: "Channel EQ", pressing: [.empty])
        #expect(s["state"] as? String == "B")
    }

    @Test func anUnreadableNeighbourIsRefusedBeforeAnyPress() async throws {
        let f = Fixture(rows: [.occupied("Channel EQ"), .unreadable])
        let r = await remove(f, slot: 0, expected: "Channel EQ", pressing: [.empty, .unreadable])
        #expect(r["state"] as? String == "C")
        let attempted = try #require(r["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(f.b.actionCalls.isEmpty)
    }

    @Test func aPluginMenuAlreadyOpenIsRefusedBeforeAnyPress() async throws {
        let f = Fixture(rows: three)
        // A foreign plug-in menu, recognised by the real reader: Audio Units, Utility and a stock
        // category with its submenu path.
        let app = f.b.element(900), window = f.b.element(901), menu = f.b.element(8000)
        let category = try #require(AccessibilityChannel.pluginInsertSpec(named: "Compressor")?.menuPaths
            .first { $0.count > 2 }?.first)
        var items: [AXUIElement] = []
        for (offset, title) in ["No Plug-in", category, "Utility", "Audio Units"].enumerated() {
            let item = f.b.element(8001 + offset)
            f.b.setAttribute(item, kAXRoleAttribute as String, kAXMenuItemRole as String)
            f.b.setAttribute(item, kAXTitleAttribute as String, title)
            items.append(item)
        }
        f.b.setAttribute(menu, kAXRoleAttribute as String, kAXMenuRole as String)
        f.b.setChildren(menu, items)
        f.b.setChildren(app, [window, menu])
        let opened = Opened()
        let result = await AccessibilityChannel.defaultRemovePlugin(
            params: ["track": "0", "slot": "1", "plugin_name": "DeEsser 2"], runtime: f.runtime,
            openMenu: { _, _ in opened.count += 1; return true },
            readbackTimeoutMs: 50)
        let r = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
        #expect(r["state"] as? String == "C")
        #expect(opened.count == 0)
        #expect(f.b.actionCalls.isEmpty)
    }

    final class Opened: @unchecked Sendable { var count = 0 }
}
