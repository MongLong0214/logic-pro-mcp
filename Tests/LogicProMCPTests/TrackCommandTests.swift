@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing

@testable import LogicProMCP

/// Delete Track and New Track With Duplicate Settings act on the selection, so name and selection are read
/// right before the one press, and the names in order prove what happened.
@Suite("Track menu commands are proved by the track names")
struct TrackCommandTests {
    /// A rail whose header elements belong to rows, as Logic's do: a change moves names, not elements.
    final class Rail: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        var pressed = 0, opened = 0
        var pressAnswer = true
        var effect: ((Rail) -> Void)?
        let app: AXUIElement, item: AXUIElement
        private(set) var names: [String] = []

        init(_ names: [String], selected: Set<Int>, duplicate: Bool = false) {
            app = b.element(1); item = b.element(9)
            let window = b.element(2), rail = b.element(3), bar = b.element(4), track = b.element(5), menu = b.element(6), other = b.element(7), sub = b.element(8)
            b.setAttribute(app, kAXMainWindowAttribute, window); b.setAttribute(app, kAXWindowsAttribute, [window])
            b.setAttribute(app, kAXMenuBarAttribute, bar); b.setAttribute(window, kAXModalAttribute, false)
            b.setChildren(window, [rail]); b.setAttribute(rail, kAXRoleAttribute, kAXListRole); b.setAttribute(rail, kAXIdentifierAttribute, "Track Headers")
            b.setAttribute(bar, kAXRoleAttribute, kAXMenuBarRole); b.setAttribute(track, kAXRoleAttribute, kAXMenuBarItemRole)
            b.setAttribute(track, kAXTitleAttribute, AXLocalePolicy.trackMenuBar.canonical); b.setAttribute(track, kAXSelectedAttribute, false)
            for e in [menu, sub] { b.setAttribute(e, kAXRoleAttribute, kAXMenuRole) }
            for (e, label) in [(other, AXLocalePolicy.trackOtherMenuItem),
                               (item, duplicate ? AXLocalePolicy.newTrackWithDuplicateSettingsMenuItem : AXLocalePolicy.deleteTrackMenuItem)] {
                b.setAttribute(e, kAXRoleAttribute, kAXMenuItemRole); b.setAttribute(e, kAXTitleAttribute, label.canonical); b.setAttribute(e, kAXEnabledAttribute, true)
            }
            b.setChildren(bar, [track]); b.setChildren(track, [menu]); b.setChildren(menu, duplicate ? [other] : [item])
            b.setChildren(other, [sub]); b.setChildren(sub, [item])
            show(names, selected: selected)
        }
        func show(_ names: [String], selected: Set<Int>) {
            self.names = names
            b.setChildren(b.element(3), names.enumerated().map { row, name in
                let h = b.element(100 + row)
                b.setAttribute(h, kAXRoleAttribute, kAXLayoutItemRole); b.setAttribute(h, kAXTitleAttribute, name)
                b.setAttribute(h, kAXSelectedAttribute, selected.contains(row)); b.setChildren(h, []); return h
            })
            b.installTrackMixer(window: b.element(2), rail: b.element(3))
        }
        var runtime: AXLogicProElements.Runtime {
            b.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { [self] element, action in
                if CFEqual(element, b.element(5)), action == kAXPressAction as String { opened += 1; b.setAttribute(item, kAXEnabledAttribute, true) }
                guard CFEqual(element, item), action == kAXPressAction as String else { return true }
                pressed += 1; effect?(self); return pressAnswer
            })
        }
        func delete(_ index: Int, _ name: String) async -> [String: Any] {
            sharedJSONObject(await AccessibilityChannel.defaultDeleteTrack(index: index, name: name, runtime: runtime).message) ?? [:]
        }
        func duplicate(_ index: Int, _ name: String) async -> [String: Any] {
            sharedJSONObject(await AccessibilityChannel.defaultDuplicateTrack(index: index, name: name, runtime: runtime, seconds: 0.1).message) ?? [:]
        }
    }
    private let three = ["Drums", "Bass", "Lead"]

    /// Before: the count fell by one, so another track's deletion was reported as this one's.
    @Test func deletingAnotherTrackIsNotTheRequestedDelete() async {
        let rail = Rail(three, selected: [1]); rail.effect = { $0.show(["Drums", "Bass"], selected: [1]) }
        #expect(await rail.delete(1, "Bass")["state"] as? String == "B")
        #expect(rail.pressed == 1)
    }

    /// Before: whatever was selected at the press was deleted.
    @Test(arguments: [Set([2]), Set([1, 2]), Set<Int>()])
    func anotherSelectionSendsNothing(_ selected: Set<Int>) async {
        let rail = Rail(three, selected: selected)
        #expect(await rail.delete(1, "Bass")["error"] as? String == "selection_not_exclusive")
        #expect(rail.pressed == 0)
        let copy = Rail(three, selected: selected, duplicate: true)
        #expect(await copy.duplicate(1, "Bass")["error"] as? String == "selection_not_exclusive")
        #expect(copy.pressed == 0)
    }

    /// A press on an item shown disabled can act, so none may come before the selection is read.
    @Test func anItemShownDisabledDeletesNothingWhileAnotherTrackIsSelected() async {
        let rail = Rail(three, selected: [2]); rail.b.setAttribute(rail.item, kAXEnabledAttribute, false)
        rail.effect = { $0.show(["Drums", "Bass"], selected: [1]) }
        #expect(await rail.delete(1, "Bass")["error"] as? String == "selection_not_exclusive")
        #expect(rail.names == three)
        #expect(rail.pressed == 0)
        let unread = Rail(three, selected: [1]); unread.b.removeAttribute(unread.item, kAXEnabledAttribute)
        #expect(await unread.delete(1, "Bass")["error"] as? String == "readback_unavailable")
        #expect(unread.pressed == 0)
    }

    @Test func anotherTrackAtTheRowSendsNothing() async {
        let rail = Rail(["Drums", "Lead", "Bass"], selected: [1])
        #expect(await rail.delete(1, "Bass")["error"] as? String == "target_identity_mismatch")
        #expect(rail.pressed == 0)
    }

    /// Before: a refused answer read "not found / not pressable" although the track was gone (#1991).
    @Test func aRefusedPressThatDeletedIsADelete() async throws {
        let rail = Rail(three, selected: [1]); rail.pressAnswer = false; rail.effect = { $0.show(["Drums", "Lead"], selected: [0]) }
        let reply = await rail.delete(1, "Bass")
        #expect(reply["state"] as? String == "A")
        let pressReturned = try #require(reply["press_returned"] as? Bool)
        #expect(!pressReturned)
    }

    @Test func twoNeighboursWithOneNameCannotBeToldApart() async throws {
        let rail = Rail(["Drums", "Bass", "Bass"], selected: [1]); rail.effect = { $0.show(["Drums", "Bass"], selected: [1]) }
        let reply = await rail.delete(1, "Bass")
        #expect(reply["state"] as? String == "B")
        let provableByName = try #require(reply["provable_by_name"] as? Bool)
        #expect(!provableByName)
    }

    /// Logic deletes a stack's members with it and does not ask (measured on 13.0).
    @Test func aStackIsDeletedOnlyWithEveryMemberInTheList() async throws {
        func stack(_ rail: Rail, row: Int, arrow value: Int?) {
            let arrow = rail.b.element(200 + row); rail.b.setAttribute(arrow, kAXRoleAttribute, kAXDisclosureTriangleRole)
            if let value { rail.b.setAttribute(arrow, kAXValueAttribute, value) }
            let header = rail.b.element(100 + row)
            rail.b.setChildren(header, rail.b.makeAXRuntime().children(header) + [arrow])
        }
        let four = ["Drums", "Sum 1", "Bass", "Lead", "Keys"]
        for folded in [0, nil] as [Int?] {
            let rail = Rail(four, selected: [1]); stack(rail, row: 1, arrow: folded)
            #expect(await rail.delete(1, "Sum 1")["error"] as? String == "unsupported_state")
            #expect(rail.pressed == 0)
        }
        let nested = Rail(four, selected: [1]); stack(nested, row: 1, arrow: 1); stack(nested, row: 3, arrow: 0)
        #expect(await nested.delete(1, "Sum 1")["error"] as? String == "unsupported_state")
        #expect(nested.pressed == 0)
        let hiding = Rail(four, selected: [1]); stack(hiding, row: 1, arrow: 1)
        let rows = TrackRows(in: hiding.b.element(2), runtime: hiding.runtime)
        func refuses(_ index: Int, hidden: Bool) throws -> Bool {
            if case .failure = try #require(rows).stackToDelete(at: index, tracksHidden: hidden, runtime: hiding.runtime.ax) { return true }
            return false
        }
        #expect(try refuses(1, hidden: true))
        #expect(try !refuses(1, hidden: false))
        #expect(try !refuses(0, hidden: true), "a plain track")
        let open = Rail(four, selected: [1]); stack(open, row: 1, arrow: 1); open.effect = { $0.show(["Drums", "Keys"], selected: [1]) }
        let reply = await open.delete(1, "Sum 1")
        #expect(reply["state"] as? String == "A")
        #expect(reply["deleted_tracks"] as? [String] == ["Sum 1", "Bass", "Lead"])
        let other = Rail(four, selected: [1]); stack(other, row: 1, arrow: 1); other.effect = { $0.show(["Sum 1", "Bass", "Lead", "Keys"], selected: [0]) }
        #expect(await other.delete(1, "Sum 1")["state"] as? String == "B")
    }

    /// Before: a wrong track's deletion was a State B that did not say which track went.
    @Test func theAnswerNamesTheTrackThatWent() async throws {
        let rail = Rail(three, selected: [1]); rail.effect = { $0.show(["Drums", "Bass"], selected: [1]) }
        let reply = await rail.delete(1, "Bass")
        #expect(reply["deleted_tracks"] as? [String] == ["Lead"])
        let undo = try #require(reply["undo"] as? String)
        #expect(undo.contains("logic_edit undo"))
        #expect(reply["read_to_press_ms"] is Int)
    }

    /// Before: Command-D and State B.
    @Test func refusedDuplicateDidNotVerifyAType() async throws {
        let result = await TrackDispatcher.handle(
            command: "duplicate", params: [:], router: ChannelRouter(), cache: StateCache()
        )
        let verified = try #require(sharedJSONObject(sharedToolText(result))?["type_verified"] as? Bool)
        #expect(!verified)
    }

    @Test(arguments: [true, false])
    func duplicateReadsOnlyTheStrip(audio: Bool) async throws {
        let rail = Rail(three, selected: [1], duplicate: true)
        rail.effect = { row in
            row.show(["Drums", "Bass", "Copy", "Lead"], selected: [2])
            let b = row.b
            let strip = b.element(401), slot = b.element(402)
            b.setChildren(b.element(2), [b.element(3), strip])
            b.setAttribute(strip, kAXRoleAttribute, kAXLayoutItemRole)
            b.setAttribute(strip, kAXHelpAttribute, "Left inspector channel strip")
            b.setAttribute(strip, kAXDescriptionAttribute, "Copy")
            b.setChildren(strip, [slot])
            b.setAttribute(slot, kAXRoleAttribute, kAXButtonRole)
            let kind = audio ? AXLocalePolicy.inputSlotHelpKeyword : AXLocalePolicy.midiEffectSlotHelpKeyword
            b.setAttribute(slot, kAXHelpAttribute, kind.canonical + ".")
        }
        let reply = await rail.duplicate(1, "Bass")
        let verified = try #require(reply["type_verified"] as? Bool)
        do {
            let held = verified == audio
            #expect(held)
        }
        #expect(reply["observed_track_type"] as? String == (audio ? "audio" : "unknown"))
    }

    @Test func aDuplicateStandsDirectlyBelowItsSource() async {
        let rail = Rail(three, selected: [1], duplicate: true); rail.effect = { $0.show(["Drums", "Bass", "Bass 2", "Lead"], selected: [2]) }
        let reply = await rail.duplicate(1, "Bass")
        #expect(reply["state"] as? String == "A")
        #expect(reply["new_track_index"] as? Int == 2)
        #expect(reply["new_track_name"] as? String == "Bass 2")
        let elsewhere = Rail(three, selected: [1], duplicate: true); elsewhere.effect = { $0.show(["Drums", "Bass", "Lead", "Audio 4"], selected: [3]) }
        #expect(await elsewhere.duplicate(1, "Bass")["state"] as? String == "B")
        #expect(elsewhere.pressed == 1)
    }

    /// Seen live: the item read disabled in the closed menu, and its press made no track.
    @Test func anItemShownDisabledIsRefreshedByOpeningTheMenu() async {
        let rail = Rail(three, selected: [1], duplicate: true); rail.b.setAttribute(rail.item, kAXEnabledAttribute, false)
        rail.effect = { $0.show(["Drums", "Bass", "Bass 2", "Lead"], selected: [2]) }
        let reply = await rail.duplicate(1, "Bass")
        #expect(reply["state"] as? String == "A")
        #expect(rail.opened == 1)
        #expect(rail.pressed == 1)
    }

    @Test func eachCommandHasOneRouteAndNoKeystroke() {
        for operation in ["track.delete", "track.duplicate"] {
            #expect(ChannelRouter.routingTable[operation] == [.accessibility])
            #expect(CGEventChannel.keyMap[operation] == nil)
            #expect(MIDIKeyCommandsChannel.mappingTable[operation] == nil)
        }
    }

    /// Refuses the rename until the track is selected, as with a hidden Mixer on Logic 13 (#1939).
    private actor SelectingChannel: Channel {
        nonisolated let id: ChannelID = .accessibility
        private(set) var operations: [String] = []
        private var selected = false
        let selects: Bool
        let wrote: Bool
        init(selects: Bool, wrote: Bool = false) { self.selects = selects; self.wrote = wrote }
        func start() async throws {}
        func stop() async {}
        func healthCheck() async -> ChannelHealth { .healthy(detail: "test") }
        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            operations.append(operation)
            if operation == "track.select", selects { selected = true; return .success(HonestContract.encodeStateA()) }
            if operation == "track.rename", selected { return .success(HonestContract.encodeStateA()) }
            return .error(HonestContract.encodeStateC(error: .selectionNotExclusive, hint: "", extras: ["write_attempted": wrote]))
        }
    }

    @Test(arguments: [(true, false, ["track.rename", "track.select", "track.rename"]), (false, false, ["track.rename", "track.select"]), (true, true, ["track.rename"])])
    func aRenameRefusedForTheSelectionSelectsAndAsksOnce(_ selects: Bool, _ wrote: Bool, _ expected: [String]) async throws {
        let router = ChannelRouter(), channel = SelectingChannel(selects: selects, wrote: wrote)
        await router.register(channel)
        let result = await TrackDispatcher.handle(command: "rename", params: ["index": .int(1), "name": .string("Lead")], router: router, cache: StateCache())
        let failed = try #require(result.isError)
        if expected.count < 3 { #expect(failed) } else { #expect(!failed) }
        #expect(await channel.operations == expected)
    }
}
