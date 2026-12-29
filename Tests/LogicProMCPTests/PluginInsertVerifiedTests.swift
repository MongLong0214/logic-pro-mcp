@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// logic_plugins.insert_verified — live validation gates (R7 / AC5 / AC17 / AC19 /
// AC21) followed by the live exact-slot popup insert path. The
// deterministic gates (mode/path/identity/inventory/slot-empty)
// fail closed BEFORE the live-write boundary; once every gate passes, the op
// drives an injected insert driver and maps its post-insert readback to:
//   - State A  ONLY when the requested plugin is observed at the requested slot
//   - State B  readback_unavailable (readback subtree unreadable)
//   - State C  insert_not_ax_automatable (every strategy ran, plugin never mounted)
//   - State C  post_insert_plugin_mismatch (driver reports a mount elsewhere)
// The post-insert readback gate is the SOLE State A path → a false verified
// insert is structurally impossible. The production driver
// (liveExactSlotPopupInsert) is exercised live; here we inject a fake so the
// gate→outcome→envelope mapping is deterministic without a running Logic Pro.

private let expectedPath = "/Users/me/Music/MySong copy.logicx"

private func addEmptySlot(_ b: FakeAXRuntimeBuilder, _ id: Int) -> AXUIElement {
    let el = b.element(id)
    b.setAttribute(el, kAXRoleAttribute as String, kAXButtonRole as String)
    b.setAttribute(el, kAXDescriptionAttribute as String, "오디오 플러그인")
    b.setAttribute(el, kAXHelpAttribute as String, "오디오 이펙트 슬롯. 오디오 이펙트를 삽입합니다.")
    return el
}

private func addOccupiedSlot(_ b: FakeAXRuntimeBuilder, _ id: Int, name: String?) -> AXUIElement {
    let group = b.element(id)
    let bypass = b.element(id * 10 + 1)
    let open = b.element(id * 10 + 2)
    b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
    if let name { b.setAttribute(group, kAXDescriptionAttribute as String, name) }
    b.setChildren(group, [bypass, open])
    b.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    b.setAttribute(bypass, kAXDescriptionAttribute as String, "바이패스")
    b.setAttribute(bypass, kAXValueAttribute as String, 0)
    b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
    b.setAttribute(open, kAXDescriptionAttribute as String, "열기")
    return group
}

/// Inserts are numbered in screen order, so a chain of several needs frames: one row per slot,
/// top-down in the order given. Single-slot fixtures stay frameless on purpose -- several tests
/// here exercise the path a slot without a frame takes.
private func framedRows(_ b: FakeAXRuntimeBuilder, _ slots: [AXUIElement]) -> [AXUIElement] {
    for (row, slot) in slots.enumerated() {
        b.setAttribute(slot, kAXPositionAttribute as String, axPoint(100, 300 + CGFloat(row) * 20))
        b.setAttribute(slot, kAXSizeAttribute as String, axSize(58, 16))
    }
    return slots
}

private func addMenu(_ b: FakeAXRuntimeBuilder, _ id: Int, children: [AXUIElement] = []) -> AXUIElement {
    let menu = b.element(id)
    b.setAttribute(menu, kAXRoleAttribute as String, kAXMenuRole as String)
    b.setChildren(menu, children)
    return menu
}

private func addMenuItem(
    _ b: FakeAXRuntimeBuilder,
    _ id: Int,
    title: String,
    children: [AXUIElement] = [],
    enabled: Bool = true
) -> AXUIElement {
    let item = b.element(id)
    b.setAttribute(item, kAXRoleAttribute as String, kAXMenuItemRole as String)
    b.setAttribute(item, kAXTitleAttribute as String, title)
    // Measured on Logic 12.3: every one of the 1090 items in an open plug-in menu exposes a readable
    // AXEnabled, and 264 of them are disabled — section headers like "Recent" among them. A fixture
    // that leaves the attribute unset models a tree Logic does not produce, and it was the reason a
    // strict pre-pick check could not be adopted.
    b.setAttribute(item, kAXEnabledAttribute as String, enabled as CFTypeRef)
    b.setChildren(item, children)
    return item
}

/// #982: whose children read fails, through both seams, as production fails it.
private enum UnreadChildren { case mixer, strip }

private func makeMixerFixture(
    _ b: FakeAXRuntimeBuilder,
    unreadChildren: UnreadChildren? = nil,
    mixerByIdentifier: Bool = false,
    stripChildren: (FakeAXRuntimeBuilder) -> [AXUIElement]
) -> AXLogicProElements.Runtime {
    let app = b.element(900)
    let window = b.element(901)
    let mixer = b.element(902)
    let strip = b.element(903)
    b.setAttribute(app, kAXMainWindowAttribute as String, window)
    b.setChildren(window, [mixer])
    b.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    b.setChildren(mixer, [strip])
    b.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setChildren(strip, stripChildren(b))
    addPluginTrackAssociation(b, window: window, strip: strip)
    guard let unreadChildren else { return b.makeLogicRuntime(appElement: app) }
    if unreadChildren == .mixer, mixerByIdentifier {
        // The older shape. Logic 12.2 and 12.3 show the layout area above, with no identifier.
        b.setAttribute(mixer, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
    }
    let failing = unreadChildren == .mixer ? mixer : strip
    return b.makeLogicRuntime(
        appElement: app,
        childrenHandler: { CFEqual($0, failing) ? [] : nil },
        childrenResultHandler: {
            CFEqual($0, failing) ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        },
        setAttributeHandler: nil, performActionHandler: nil)
}

/// A driver that records its inputs and returns a canned outcome. Used to verify
/// the gate→outcome→envelope mapping without driving any live UI. The driver is
/// invoked at most once per test (sequentially, under --no-parallel), so plain
/// mutable recording is race-free here; `@unchecked Sendable` documents that.
private final class FakeInsertDriver: @unchecked Sendable {
    private(set) var invoked = false
    private(set) var lastTrack: Int?
    private(set) var lastInsert: Int?
    private(set) var lastPluginID: String?
    private(set) var lastQuery: String?
    private let outcome: AccessibilityChannel.InsertDriverOutcome
    private let trace: [String: Any]

    init(
        outcome: AccessibilityChannel.InsertDriverOutcome,
        trace: [String: Any] = ["fake": true]
    ) {
        self.outcome = outcome
        self.trace = trace
    }

    var driver: AccessibilityChannel.PluginInsertDriver {
        { track, insert, pluginID, query, _ in
            self.invoked = true
            self.lastTrack = track
            self.lastInsert = insert
            self.lastPluginID = pluginID
            self.lastQuery = query
            return (self.outcome, self.trace)
        }
    }
}

/// A driver that fails the test if ever invoked — used to assert that a gate
/// short-circuits BEFORE the live-write boundary.
private let neverCalledDriver: AccessibilityChannel.PluginInsertDriver = { _, _, _, _, _ in
    Issue.record("insert driver must not run when a gate fails closed")
    return (.mountMismatch(observedName: nil), [:])
}

/// Deterministic fake rollback so the gate's rollback reporting is hermetic (no
/// live Logic / AppleScript). Defaults to a confirmed-removal result.
private func fakeRollback(
    attempted: Bool = true, succeeded: Bool = true
) -> AccessibilityChannel.PluginInsertRollback {
    { _, _, _, _ in
        AccessibilityChannel.RollbackResult(
            undo: attempted ? .pressed : .refused("test"), succeeded: succeeded, leftOnStrip: nil
        )
    }
}

/// Counts how many times the injected undo-click ran (P1-2 re-undo guard test).
/// Invoked sequentially under --no-parallel, so plain mutation is race-free here.
private final class ClickCounter: @unchecked Sendable {
    private(set) var count = 0
    func bump() { count += 1 }
}

private func runInsert(
    _ params: [String: String],
    runtime: AXLogicProElements.Runtime,
    frontDoc: String? = expectedPath,
    driver: @escaping AccessibilityChannel.PluginInsertDriver = neverCalledDriver,
    rollback: @escaping AccessibilityChannel.PluginInsertRollback = fakeRollback()
) async -> [String: Any] {
    let result = await AccessibilityChannel.defaultInsertVerified(
        params: params, runtime: runtime, frontDocumentPath: { frontDoc },
        insertDriver: driver, rollback: rollback
    )
    return try! JSONSerialization.jsonObject(with: result.message.data(using: .utf8)!) as! [String: Any]
}

private func insertParams(
    track: String = "0", insert: String = "0",
    plugin: String = "Gain", mode: String = "duplicate_applyback",
    path: String? = expectedPath
) -> [String: String] {
    var p = ["track": track, "insert": insert, "plugin": plugin, "mode": mode]
    if let path { p["project_expected_path"] = path }
    return p
}

// MARK: - State A: post-insert readback confirms the requested plugin at slot K

@Test func testInsertVerifiedStateAWhenReadbackConfirmsMount() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 940)] }
    let fake = FakeInsertDriver(
        outcome: .mounted(slot: 0, pluginID: "logic.stock.effect.gain", observedName: "Gain"),
        trace: ["winning_strategy": "row_double_click", "track_select_verified": true]
    )
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)

    #expect(obj["state"] as? String == "A")
    #expect((obj["success"] as? Bool)!)
    #expect((obj["verified"] as? Bool)!)
    #expect(obj["hc_schema"] as? Int == 2)
    #expect(obj["observed_plugin_id"] as? String == "logic.stock.effect.gain")
    #expect(obj["observed_plugin_name"] as? String == "Gain")
    #expect(obj["observed_slot"] as? Int == 0)
    #expect(obj["write_source"] as? String == "ax_exact_slot_popup")
    #expect(obj["verify_source"] as? String == "ax_plugin_inventory")
    let trace = obj["select_trace"] as? [String: Any]
    #expect(trace?["winning_strategy"] as? String == "row_double_click")
    #expect(trace?["selection_note"] == nil)
    let identity = obj["target_identity"] as? [String: Any]
    #expect(identity?["track_index"] as? Int == 0)
    #expect(identity?["insert"] as? Int == 0)
    #expect(identity?["plugin_id"] as? String == "logic.stock.effect.gain")
    // The driver received the canonical id + display-name search query.
    #expect(fake.invoked)
    #expect(fake.lastPluginID == "logic.stock.effect.gain")
    #expect(fake.lastQuery == "Gain")
    #expect(fake.lastInsert == 0)
}

@Test func testSlotPopupAnchorMustBeNearTargetSlotBeforeCommit() {
    let b = FakeAXRuntimeBuilder()
    let slot = addEmptySlot(b, 8000)
    b.setAttribute(slot, kAXPositionAttribute as String, axPoint(400, 300))
    b.setAttribute(slot, kAXSizeAttribute as String, axSize(70, 18))

    let nearMenu = addMenu(b, 8010)
    b.setAttribute(nearMenu, kAXPositionAttribute as String, axPoint(390, 280))
    b.setAttribute(nearMenu, kAXSizeAttribute as String, axSize(240, 420))

    let farMenu = addMenu(b, 8020)
    b.setAttribute(farMenu, kAXPositionAttribute as String, axPoint(30, 30))
    b.setAttribute(farMenu, kAXSizeAttribute as String, axSize(240, 420))

    let runtime = b.makeAXRuntime()
    #expect(AccessibilityChannel.slotPopupMenuIsAnchored(nearMenu, toSlot: slot, runtime: runtime))
    #expect(!AccessibilityChannel.slotPopupMenuIsAnchored(farMenu, toSlot: slot, runtime: runtime))
}

@Test func testPopupExactLeafDiscoveryDoesNotDependOnLocalizedCategoryNames() {
    let b = FakeAXRuntimeBuilder()
    let gain = addMenuItem(b, 8110, title: "Gain")
    let localizedCategoryMenu = addMenu(b, 8111, children: [gain])
    let localizedCategory = addMenuItem(b, 8112, title: "Dienstprogramme", children: [localizedCategoryMenu])
    let root = addMenu(b, 8113, children: [localizedCategory])

    let paths = AccessibilityChannel.popupExactLeafPaths(
        displayName: "Gain", rootMenu: root, runtime: b.makeAXRuntime()
    )

    #expect(paths.map { $0.joined(separator: " > ") } == ["Dienstprogramme > Gain"])
}

@Test func testPopupExactLeafDiscoveryPrefersDirectRootRecentItem() {
    let b = FakeAXRuntimeBuilder()
    let directGain = addMenuItem(b, 8120, title: "Gain")
    let nestedGain = addMenuItem(b, 8121, title: "Gain")
    let localizedCategoryMenu = addMenu(b, 8122, children: [nestedGain])
    let localizedCategory = addMenuItem(b, 8123, title: "Utilitaires", children: [localizedCategoryMenu])
    let root = addMenu(b, 8124, children: [directGain, localizedCategory])

    let path = AccessibilityChannel.preferredPopupExactLeafPath(
        displayName: "Gain", rootMenu: root, runtime: b.makeAXRuntime()
    )

    #expect(path == ["Gain"])
}

// MARK: - State B: readback subtree unreadable after the insert

@Test func testInsertVerifiedReadbackUnavailableIsStateB() async throws {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 941)] }
    let fake = FakeInsertDriver(outcome: .readbackUnavailable)
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)

    #expect(obj["state"] as? String == "B")
    #expect(obj["reason"] as? String == "readback_unavailable")
    #expect(!((obj["verified"] as? Bool)!))
    #expect((obj["write_attempted"] as? Bool)!)
    let safeToRetry = try #require(obj["safe_to_retry"] as? Bool)
    #expect(!safeToRetry)
    #expect(obj["select_trace"] != nil)
}

// MARK: - State C: transient pre-mount setup failure is retry-able (P2-3)

@Test func testInsertVerifiedTransientSetupFailureIsRetryable() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 942)] }
    // The driver reports a transient UI-setup failure (e.g. the search dialog was
    // not ready) — this is distinct from the permanent insert_not_ax_automatable
    // and must be retry-able with no write attempted.
    let fake = FakeInsertDriver(outcome: .transientSetupFailure(stage: "search_field_not_found"))
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)

    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "insert_setup_failed")
    #expect(obj["setup_stage"] as? String == "search_field_not_found")
    #expect((obj["safe_to_retry"] as? Bool)!)
    #expect(!((obj["write_attempted"] as? Bool)!))
}

@Test func testInsertVerifiedPostCommitTimeoutIsStateB() async throws {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 942)] }
    // The live driver stops after a strategy appears to dismiss/commit the dialog
    // but readback never observes the requested plugin. This prevents stale
    // stale clicks after a popup/menu commit changed the UI.
    let fake = FakeInsertDriver(outcome: .postCommitTimeout(strategy: "slot_popup_axpick_menu_select"))
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)

    #expect(obj["state"] as? String == "B")
    #expect(obj["reason"] as? String == "readback_unavailable")
    #expect(obj["commit_strategy"] as? String == "slot_popup_axpick_menu_select")
    let safeToRetry = try #require(obj["safe_to_retry"] as? Bool)
    #expect(!safeToRetry)
    #expect((obj["write_attempted"] as? Bool)!)
}

@Test func testInsertVerifiedRollbackFailedAbortsStateC() async throws {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 942)] }
    // A stray mount that cannot be rolled back is terminal: the driver must not
    // keep trying fallback strategies and later report State A with residue left
    // in the project.
    let rollback = AccessibilityChannel.RollbackResult(
        undo: .pressed, succeeded: false, leftOnStrip: ["Third Party FX"]
    )
    let fake = FakeInsertDriver(
        outcome: .rollbackFailed(
            slot: 3,
            pluginID: nil,
            observedName: "Third Party FX",
            rollback: rollback
        )
    )
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)

    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "rollback_failed")
    #expect(obj["observed_slot"] as? Int == 3)
    #expect(obj["observed_plugin_name"] as? String == "Third Party FX")
    #expect((obj["rollback_attempted"] as? Bool)!)
    #expect(!((obj["rollback_succeeded"] as? Bool)!))
    #expect(obj["left_on_strip"] as? [String] == ["Third Party FX"])
    #expect((obj["write_attempted"] as? Bool)!)
    let recoveryAction = try #require(obj["recovery_action"] as? String)
    #expect(recoveryAction.contains("the one rollback attempt ended"))
    #expect(recoveryAction.contains("removal of the partial effect was not confirmed"))
    #expect(!recoveryAction.contains("observed partial effect remains"))
    #expect(recoveryAction.contains("operation terminated with no further writes"))
    #expect(!recoveryAction.lowercased().contains("manually"))
}

// MARK: - State C: every strategy ran, requested plugin never mounted

@Test func testInsertVerifiedMountMismatchIsHonestStateC() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 942)] }
    let fake = FakeInsertDriver(outcome: .mountMismatch(observedName: nil))
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)

    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "insert_not_ax_automatable")
    #expect((obj["write_attempted"] as? Bool)!)
    #expect(!((obj["safe_to_retry"] as? Bool)!))
    #expect(((obj["what_was_observed"] as? String)?.contains("exact slot popup"))!)
}

@Test func testInsertVerifiedMountMismatchReportsObservedName() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 943)] }
    // A different plugin lingered in the slot after rollback failed.
    let fake = FakeInsertDriver(outcome: .mountMismatch(observedName: "Channel EQ"))
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)
    #expect(obj["error"] as? String == "insert_not_ax_automatable")
    #expect(obj["observed_plugin_name"] as? String == "Channel EQ")
}

// MARK: - State C: driver reports a mount of the WRONG plugin → plugin mismatch

@Test func testInsertVerifiedDriverWrongPluginIsPluginMismatch() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 944)] }
    // The driver observed a DIFFERENT plugin mount than requested (Gain asked,
    // Compressor appeared) — identity mismatch is post_insert_plugin_mismatch.
    let fake = FakeInsertDriver(
        outcome: .mounted(slot: 0, pluginID: "logic.stock.effect.compressor", observedName: "Compressor")
    )
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime, driver: fake.driver)
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "post_insert_plugin_mismatch")
    #expect(obj["observed_plugin_id"] as? String == "logic.stock.effect.compressor")
    #expect((obj["write_attempted"] as? Bool)!)
}

// MARK: - insert:K honesty — wrong-slot readback still fails closed

@Test func testInsertVerifiedLandedAtDifferentSlotFailsClosed() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 945)] }
    // Requested insert 0, but the insert driver reported the correct plugin at
    // slot 6 — fail closed with insert_landed_at_different_slot + observed_slot,
    // never a false "verified at 0". The (faked) rollback confirmed removal.
    let fake = FakeInsertDriver(
        outcome: .mounted(slot: 6, pluginID: "logic.stock.effect.gain", observedName: "Gain")
    )
    let obj = await runInsert(
        insertParams(insert: "0"), runtime: runtime, driver: fake.driver,
        rollback: fakeRollback(attempted: true, succeeded: true)
    )
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "insert_landed_at_different_slot")
    #expect(obj["observed_slot"] as? Int == 6)
    #expect((obj["rollback_attempted"] as? Bool)!)
    #expect((obj["rollback_succeeded"] as? Bool)!)
    #expect((obj["write_attempted"] as? Bool)!)
}

@Test func testInsertVerifiedLandedAtDifferentSlotReportsRollbackFailureHonestly() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 945)] }
    // The rollback could not confirm removal — the channel must report it
    // honestly (rollback_succeeded:false), never claim a clean rollback.
    let fake = FakeInsertDriver(
        outcome: .mounted(slot: 6, pluginID: "logic.stock.effect.gain", observedName: "Gain")
    )
    let obj = await runInsert(
        insertParams(insert: "0"), runtime: runtime, driver: fake.driver,
        rollback: fakeRollback(attempted: true, succeeded: false)
    )
    #expect(obj["error"] as? String == "insert_landed_at_different_slot")
    #expect((obj["rollback_attempted"] as? Bool)!)
    #expect(!((obj["rollback_succeeded"] as? Bool)!))
}

@Test func testInsertVerifiedNonFirstFreeRequestStillDrivesInsert() async {
    let b = FakeAXRuntimeBuilder()
    // slot 0 empty, slot 1 empty; requesting insert 1 is no longer pre-rejected —
    // The insert driver runs for any empty readable slot; the gate compares the
    // observed slot against the requested one.
    let runtime = makeMixerFixture(b) { b in framedRows(b, [addEmptySlot(b, 945), addEmptySlot(b, 946)]) }
    let fake = FakeInsertDriver(
        outcome: .mounted(slot: 1, pluginID: "logic.stock.effect.gain", observedName: "Gain")
    )
    let obj = await runInsert(insertParams(insert: "1"), runtime: runtime, driver: fake.driver)
    #expect(obj["state"] as? String == "A", "driver-detected slot 1 matches requested insert 1")
    #expect(fake.invoked)
    #expect(fake.lastInsert == 1)
}

@Test func testInsertVerifiedFirstFreeSlotProceedsToDriver() async {
    let b = FakeAXRuntimeBuilder()
    // slot 0 occupied, slot 1 empty; requesting insert 1 is OK.
    let runtime = makeMixerFixture(b) { b in
        framedRows(b, [addOccupiedSlot(b, 947, name: "Compressor"), addEmptySlot(b, 948)])
    }
    let fake = FakeInsertDriver(
        outcome: .mounted(slot: 1, pluginID: "logic.stock.effect.gain", observedName: "Gain")
    )
    let obj = await runInsert(insertParams(insert: "1"), runtime: runtime, driver: fake.driver)
    #expect(obj["state"] as? String == "A")
    #expect(fake.invoked)
    #expect(fake.lastInsert == 1)
}

// MARK: - AC5: occupied slot refusal (gate fails BEFORE the live-write boundary)

@Test func testInsertVerifiedRefusesOccupiedSlot() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in
        framedRows(b, [addEmptySlot(b, 910), addOccupiedSlot(b, 911, name: "Compressor")])
    }
    // insert 1 is occupied → slot_occupied, no silent replace.
    let obj = await runInsert(insertParams(insert: "1"), runtime: runtime)
    #expect(obj["error"] as? String == "slot_occupied")
    #expect(!((obj["write_attempted"] as? Bool)!))
    #expect((obj["target_identity"] as? [String: Any])?["plugin_id"] as? String == "logic.stock.effect.gain")
    // The slot was never pressed — the gate refuses before any UI mutation.
    #expect(b.actionCalls.isEmpty)
}

// MARK: - AC21: occupied-unreadable slot is never write-safe

@Test func testInsertVerifiedRefusesOccupiedUnreadableSlot() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in
        [addOccupiedSlot(b, 920, name: nil)] // occupied-unreadable
    }
    // An occupied-unreadable slot makes the whole snapshot incomplete, so the
    // op is refused with incomplete_inventory BEFORE the slot-occupied check —
    // either way it is never treated as empty/overwritten (AC21 / R3).
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime)
    let error = obj["error"] as? String
    #expect(error == "incomplete_inventory" || error == "slot_occupied",
            "an occupied-unreadable slot is never write-safe")
    #expect(!((obj["write_attempted"] as? Bool)!))
}

// MARK: - incomplete inventory refusal (R3)

@Test func testInsertVerifiedRefusesIncompleteInventory() async {
    let b = FakeAXRuntimeBuilder()
    // target slot 0 is empty, but slot 1 is unreadable → complete:false →
    // incomplete_inventory even though the target itself is readable (fail-closed).
    let runtime = makeMixerFixture(b) { b in
        framedRows(b, [addEmptySlot(b, 930), addOccupiedSlot(b, 931, name: nil)])
    }
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime)
    #expect(obj["error"] as? String == "incomplete_inventory")
    #expect(!((obj["write_attempted"] as? Bool)!))
}

// MARK: - #982: children that did not read are refused as such

@Test(arguments: [(true, true), (true, false), (false, false)])
func testInsertVerifiedRefusesUnreadChildrenAsUnread(mixerUnread: Bool, mixerByIdentifier: Bool) async throws {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(
        b, unreadChildren: mixerUnread ? .mixer : .strip, mixerByIdentifier: mixerByIdentifier
    ) { b in
        [addEmptySlot(b, 9825)]
    }
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime)
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "incomplete_inventory")
    #expect(!(try #require(obj["write_attempted"] as? Bool)))
    let observed = try #require(obj["what_was_observed"] as? String)
    #expect(observed == (mixerUnread ? "the mixer's children did not read" : "the strip's children did not read"))
}

@Test func testVerifiedDiffSnapshotRefusesUnreadableSlots() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in
        framedRows(b, [addEmptySlot(b, 932), addOccupiedSlot(b, 933, name: nil)])
    }

    let snapshot = AccessibilityChannel.fullStripInventory(track: 0, runtime: runtime)
    #expect(snapshot == nil, "verified insert diff must not treat unreadable existing slots as newly mounted later")
}

// MARK: - mode / path / identity gates (still fail closed before the driver)

@Test func testInsertVerifiedConfirmedLiveBlocked() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 950)] }
    let obj = await runInsert(insertParams(mode: "confirmed_live"), runtime: runtime)
    #expect(obj["error"] as? String == "unsupported_mode")
    #expect(!((obj["write_attempted"] as? Bool)!))
}

@Test func testInsertVerifiedMissingPathBlocked() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 960)] }
    let obj = await runInsert(insertParams(path: nil), runtime: runtime)
    #expect(obj["error"] as? String == "project_path_required")
    #expect(!((obj["write_attempted"] as? Bool)!))
}

@Test func testInsertVerifiedPathMismatchBlocked() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 965)] }
    // Front document path disagrees with project_expected_path → identity gate.
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime,
                              frontDoc: "/Users/me/Music/Other.logicx")
    #expect(obj["error"] as? String == "project_identity_mismatch")
    #expect(!((obj["write_attempted"] as? Bool)!))
}

@Test func testInsertVerifiedNoiseGateNotInsertable() async {
    // Noise Gate is identity-only, excluded from the insertable allowlist (R5).
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 970)] }
    let obj = await runInsert(insertParams(plugin: "Noise Gate"), runtime: runtime)
    #expect(obj["error"] as? String == "unknown_plugin_identity")
    #expect(!((obj["write_attempted"] as? Bool)!))
}

@Test func testInsertVerifiedUnknownIdentityBlocked() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 980)] }
    let obj = await runInsert(insertParams(plugin: "com.apple.logic.gain"), runtime: runtime)
    #expect(obj["error"] as? String == "unknown_plugin_identity")
    #expect(!((obj["write_attempted"] as? Bool)!))
}

// MARK: - Compressor also routes through the driver (not plugin-specific)

@Test func testInsertVerifiedCompressorReachesStateAViaDriver() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 990)] }
    let fake = FakeInsertDriver(
        outcome: .mounted(slot: 0, pluginID: "logic.stock.effect.compressor", observedName: "Compressor")
    )
    let obj = await runInsert(insertParams(insert: "0", plugin: "Compressor"), runtime: runtime, driver: fake.driver)
    #expect(obj["state"] as? String == "A")
    #expect((obj["target_identity"] as? [String: Any])?["plugin_id"] as? String == "logic.stock.effect.compressor")
    #expect(fake.lastQuery == "Compressor")
}

// MARK: - verifiedUndoPluginInsert removal-confirmation honesty (P2 Issue 2)
// Hermetic: an injected undo + a fake inventory.

@Test func testVerifiedUndoUnverifiableStrayNeverReportsSuccess() async {
    // A non-allowlisted stray mounted (plugin_id resolves to nil) and was reported
    // with NEITHER an id NOR a slot — removal is structurally unverifiable, so the
    // rollback must NOT claim success (the pre-fix code returned succeeded:true).
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in
        [addOccupiedSlot(b, 700, name: "Roland TR-909")] // non-allowlisted → pluginID nil
    }
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0, strayPluginID: nil, straySlot: nil, runtime: runtime,
        undo: { _ in .pressed }
    )
    #expect(!(result.succeeded), "unverifiable removal must never report succeeded:true")
}

@Test func testVerifiedUndoKnownSlotStillOccupiedReportsFailure() async {
    // Known slot, unknown id: the slot is STILL occupied after undo → not removed.
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in
        [addOccupiedSlot(b, 710, name: "Roland TR-909")]
    }
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0, strayPluginID: nil, straySlot: 0, runtime: runtime,
        undo: { _ in .pressed }
    )
    #expect(!(result.succeeded), "a slot still occupied after undo is not a confirmed removal")
}

@Test func testVerifiedUndoKnownSlotNowEmptyReportsSuccess() async {
    // Known slot, now empty after undo → confirmed removal → succeeded:true.
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 720)] } // slot 0 empty
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0, strayPluginID: nil, straySlot: 0, runtime: runtime,
        undo: { _ in .pressed }
    )
    #expect(result.succeeded, "an emptied slot is a confirmed removal")
    #expect(result.attempted)
}

@Test func testVerifiedUndoKnownIdRemovedReportsSuccess() async {
    // Known id (allowlisted Gain), absent everywhere after undo → confirmed gone.
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 730)] } // no Gain present
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0, strayPluginID: "logic.stock.effect.gain", straySlot: nil, runtime: runtime,
        undo: { _ in .pressed }
    )
    #expect(result.succeeded)
}

// P1-1: a non-allowlisted stray (nil id) is removable by NAME at its known slot.
@Test func testVerifiedUndoNilIdStrayRemovedByNameReportsSuccess() async {
    // Slot 0 now holds a DIFFERENT name than the stray → confirmed removed by name.
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addOccupiedSlot(b, 740, name: "Compressor")] }
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0, strayPluginID: nil, straySlot: 0, strayName: "Roland TR-909",
        runtime: runtime, undo: { _ in .pressed }
    )
    #expect(result.succeeded, "slot name differs from the stray → removal confirmed by name (P1-1)")
}

// P1-2 data-safety: an UNVERIFIABLE state must NOT trigger a second Undo click
// (a blind retry could undo a prior user action).
@Test func testVerifiedUndoUnverifiableDoesNotReUndo() async {
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in [addEmptySlot(b, 750)] }
    let counter = ClickCounter()
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0, strayPluginID: nil, straySlot: nil, runtime: runtime,
        undo: { _ in counter.bump(); return .pressed }
    )
    #expect(!(result.succeeded))
    #expect(counter.count == 1, "unverifiable removal must click Undo at most once (no blind re-undo)")
}

// MARK: - #234 zero-slot slot-addressing diagnostics (AC-5)

@Test func testInsertVerifiedZeroSlotsStateCDistinctDiagnostics() async {
    // A zero-slot (Master-shaped) strip through the insert slot-addressing guard.
    // Pre-#234 this reported the bare "slot 0 is out of range (0 slots)"; now the
    // observation names the real condition (insert_section_not_enumerable
    // semantics) and carries the recovery hint. Still State C with its existing
    // invalid_params code — writes never soften to State B — and no write is
    // attempted (the gate fails closed before the live-write boundary).
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in masterShapedStripChildren(b, base: 970) }
    let obj = await runInsert(insertParams(insert: "0"), runtime: runtime)

    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "invalid_params")
    #expect(!((obj["write_attempted"] as? Bool)!))
    let observed = (obj["what_was_observed"] as? String) ?? ""
    #expect(observed.contains("no enumerable insert slots"))
    let hint = (obj["recovery_hint"] as? String) ?? ""
    #expect(hint.contains("Master"))
    #expect(hint.contains("No automatic recovery established"))
    #expect(!hint.contains("Mixer reveal did not"))
}

@Test func testLegacyInsertPluginZeroSlotsHint() async {
    // Legacy logic_mixer.insert_plugin against a zero-slot strip keeps its
    // element_not_found code and visible_slots:0 field, but its hint now names the
    // insert-section-not-enumerable condition instead of the generic out-of-range
    // message (AC-5). The gate fails before menu selection.
    let b = FakeAXRuntimeBuilder()
    let runtime = makeMixerFixture(b) { b in masterShapedStripChildren(b, base: 980) }
    let result = await AccessibilityChannel.defaultInsertPlugin(
        params: ["track": "0", "slot": "0", "plugin_name": "Gain"],
        runtime: runtime,
        selectPlugin: { _, _, _, _ in
            Issue.record("a zero-slot strip must fail before menu selection")
            return .selected(.pressed(leaf: "Stereo"))
        }
    )
    #expect(!result.isSuccess)
    let obj = try! JSONSerialization.jsonObject(with: result.message.data(using: .utf8)!) as! [String: Any]
    #expect(obj["error"] as? String == "element_not_found")
    #expect(obj["visible_slots"] as? Int == 0)
    #expect(b.actionCalls.isEmpty)
    let hint = (obj["hint"] as? String) ?? ""
    #expect(hint.contains("no enumerable insert slots"))
}

// MARK: - #425: coordinate-free slot-popup navigation


/// Captures calls that pass through the injected AX action runtime seam. The
/// tests run sequentially, so this deliberately lightweight recorder is safe.
private final class AXActionRecorder: @unchecked Sendable {
    private(set) var calls: [(elementID: Int, action: String)] = []
    private(set) var attributeWrites: [(elementID: Int, attribute: String, popupWasOpen: Bool)] = []

    func record(elementID: Int, action: String) {
        calls.append((elementID, action))
    }

    func recordAttributeWrite(elementID: Int, attribute: String, popupWasOpen: Bool = false) {
        attributeWrites.append((elementID, attribute, popupWasOpen))
    }

    func contains(elementID: Int, action: String) -> Bool {
        calls.contains { $0.elementID == elementID && $0.action == action }
    }

    func count(elementID: Int, action: String) -> Int {
        calls.count { $0.elementID == elementID && $0.action == action }
    }

    func touched(elementID: Int) -> Bool {
        calls.contains { $0.elementID == elementID }
            || attributeWrites.contains { $0.elementID == elementID }
    }

    func nonTargetActionCount(targetElementID: Int) -> Int {
        calls.count { $0.elementID != targetElementID }
    }

    func nonTargetAttributeWriteCount(targetElementID: Int) -> Int {
        attributeWrites.count { $0.elementID != targetElementID }
    }
}

private final class SlotOccupier: @unchecked Sendable {
    private let performOccupancy: () -> Void

    init(_ performOccupancy: @escaping () -> Void) {
        self.performOccupancy = performOccupancy
    }

    func occupy() {
        performOccupancy()
    }
}

@Test func testPlugin425RecursiveDiscoveryReadsAttachedSubmenusWithoutActuatingThem() async throws {
    let b = FakeAXRuntimeBuilder()
    let target = addMenuItem(b, 9100, title: "Gain")
    let vendorMenu = addMenu(b, 9101, children: [target])
    let vendor = addMenuItem(b, 9102, title: "Fabricant", children: [vendorMenu])
    let categoryMenu = addMenu(b, 9103, children: [vendor])
    let category = addMenuItem(b, 9104, title: "Dienstprogramme", children: [categoryMenu])
    let searchField = b.element(9106)
    b.setAttribute(searchField, kAXRoleAttribute as String, kAXTextFieldRole as String)
    let rootMenu = addMenu(b, 9105, children: [searchField, category])
    let actions = AXActionRecorder()
    let runtime = b.makeAXRuntime(
        setAttributeHandler: { element, attribute, _ in
            actions.recordAttributeWrite(elementID: b.elementID(element), attribute: attribute)
            return true
        },
        performActionHandler: { element, action in
            actions.record(elementID: b.elementID(element), action: action)
            return true
        }
    )

    let click = await AccessibilityChannel.clickPluginInAnchoredSlotPopup(
        pluginID: "logic.stock.effect.gain",
        displayName: "Gain",
        rootMenu: rootMenu,
        runtime: runtime
    )

    #expect(actions.nonTargetActionCount(targetElementID: b.elementID(target)) == 0)
    #expect(actions.nonTargetAttributeWriteCount(targetElementID: b.elementID(target)) == 0)
    #expect(actions.attributeWrites.isEmpty)
    let result = try #require(click)
    #expect(result.path == ["Dienstprogramme", "Fabricant", "Gain"])
    #expect(actions.count(elementID: b.elementID(target), action: kAXPickAction as String) == 1)
}

@Test func testPlugin425LeafSelectionHasNoCoordFreeStrategyDiscriminator() async throws {
    let b = FakeAXRuntimeBuilder()
    let target = addMenuItem(b, 9110, title: "Gain")
    let rootMenu = addMenu(b, 9111, children: [target])
    let click = await AccessibilityChannel.clickPluginInAnchoredSlotPopup(
        pluginID: "logic.stock.effect.gain",
        displayName: "Gain",
        rootMenu: rootMenu,
        runtime: b.makeAXRuntime()
    )

    let result = try #require(click)
    let storedPropertyNames = Mirror(reflecting: result).children.compactMap(\.label)
    #expect(!storedPropertyNames.contains("coordFree"))
}

private let coordFreeExpectedPath = "/Users/me/Music/CoordFree425 copy.logicx"

private final class SelectionBindingReadFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var selected = false
    private var consumed = false
    func markSelected() { lock.withLock { selected = true } }
    func consume() -> Bool {
        lock.withLock {
            guard selected && !consumed else { return false }
            consumed = true
            return true
        }
    }
    var wasConsumed: Bool { lock.withLock { consumed } }
}

private enum PostOpenerDrift: String, Sendable {
    case nameReadFailure, occupiedSlot, replacementSlot
}

private final class SlotPopupOpenedState: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    func markOpened() { lock.withLock { opened = true } }
    var isOpened: Bool { lock.withLock { opened } }
}

private struct SlotPopupInsertFixture {
    let builder: FakeAXRuntimeBuilder
    let runtime: AXLogicProElements.Runtime
    let ownerWindowID: Int
    let otherWindowID: Int
    let trackHeadersGroupID: Int
    let slotItemID: Int
    let categoryItemID: Int?
    let nonMatchingLeafItemID: Int?
    let nonMatchingFormatLeafItemIDs: [Int]
    let formatNamedCategoryItemID: Int?
    let leafItemID: Int
    let actions: AXActionRecorder
    let selectionBindingReadFailure: SelectionBindingReadFailure
    let slotOccupier: SlotOccupier
    let nonFormatSubmenuItemIDs: [Int]
    let nonTerminalFormatEntryID: Int?
    let searchFieldID: Int
    let leftoverMenuItemID: Int?
    var editorClosePresses = MutableBox(0)
}

/// #1417 — an editor window appearing after the leaf pick, as Logic 13 shows one (AXDialog titled
/// with the track name, close button, plug-in and track header texts).
enum Late1417Editor {
    /// The pick does not mount within the first 2 s poll; Gain mounts at the target slot about
    /// 2.4 s after the pick and its editor opens with it.
    case mountsLateWithItsEditor
    case frontEditor
    case redraw, redrawWithPeerEdit, receiverRedraw, peerRedraw
    /// The peer stands outside the view and is drawn only with the redraw (LB-204); the second also changes its name.
    case redrawUndrawnPeer, redrawUndrawnPeerRenamed
    case slotLostOnClose
    case visibleWhenMixerRaised
    /// Nothing mounts; a Gain editor on the same track (one the user opened) appears instead.
    case foreignEditorWithoutMount
}

/// The full AX tree the real insert driver walks. The action handler models the
/// separately-observed effects of opening a popup, revealing a submenu, and
/// mounting a plugin, while its Bool return independently models AX's unreliable
/// status code.
private func makeSlotPopupInsertFixture(
    popupAppearsAfterSlotOpen: Bool = true,
    slotOpenResult: Bool = true,
    includeCategory: Bool = false,
    includeNonMatchingLeaf: Bool = false,
    includeNonMatchingLeafFormatMenu: Bool = false,
    includeFormatNamedCategoryEntry: Bool = false,
    includeFormatLeaf: Bool = false,
    leafPickResult: Bool = true,
    mountGainOnLeafPick: Bool = false,
    occupySlotOnWindowRaise: Bool = false,
    occupySlotAtBaseline: Bool = false,
    includeNonFormatSubmenu: Bool = false,
    includeNonTerminalFormatEntry: Bool = false,
    leftoverNeighbourMenuVisible: Bool = false,
    includeOtherMixerWindow: Bool = false,
    failBindingReadOnceAfterSelection: Bool = false,
    postOpenerDrift: PostOpenerDrift? = nil,
    late1417Editor: Late1417Editor? = nil,
    unreadableSiblingAfterMount: Bool = false,
    missingFirstGroup: MutableBox<Bool>? = nil, failFirstGroupAtBaseline: Bool = false,
    failedGroupReads: MutableBox<Int> = MutableBox(0)
) -> SlotPopupInsertFixture {
    let b = FakeAXRuntimeBuilder()
    let app = b.element(9000)
    let window = b.element(9001)
    let headersGroup = b.element(9002)
    let headerRow = b.element(9003)
    let mixer = b.element(9004)
    let strip = b.element(9005)
    let slot = b.element(9006)
    let popupMenu = b.element(9007)
    let gainItem = b.element(9008)
    let searchField = b.element(9009)
    let categoryItem = includeCategory ? b.element(9010) : nil
    let categoryMenu = includeCategory ? b.element(9011) : nil
    let nonMatchingLeafItem = includeNonMatchingLeaf ? b.element(9016) : nil
    let nonMatchingFormatMenu = includeNonMatchingLeafFormatMenu ? b.element(9017) : nil
    let nonMatchingFormatMono = includeNonMatchingLeafFormatMenu ? b.element(9018) : nil
    let nonMatchingFormatMonoToStereo = includeNonMatchingLeafFormatMenu ? b.element(9019) : nil
    let formatNamedCategoryItem = includeFormatNamedCategoryEntry ? b.element(9020) : nil
    let leftoverMenu = leftoverNeighbourMenuVisible ? b.element(9040) : nil
    let leftoverSearch = leftoverNeighbourMenuVisible ? b.element(9041) : nil
    let leftoverItem = leftoverNeighbourMenuVisible ? b.element(9042) : nil
    let nonTerminalFormatMenu = includeNonTerminalFormatEntry ? b.element(9034) : nil
    let nonTerminalFormatEntry = includeNonTerminalFormatEntry ? b.element(9035) : nil
    let nonTerminalFormatChild = includeNonTerminalFormatEntry ? b.element(9036) : nil
    let nonTerminalFormatChildMenu = includeNonTerminalFormatEntry ? b.element(9037) : nil
    let nonFormatSubmenu = includeNonFormatSubmenu ? b.element(9031) : nil
    let nonFormatEntryA = includeNonFormatSubmenu ? b.element(9032) : nil
    let nonFormatEntryB = includeNonFormatSubmenu ? b.element(9033) : nil
    let formatLeafItem = includeFormatLeaf ? b.element(9014) : nil
    let formatMenu = includeFormatLeaf ? b.element(9015) : nil

    // Track header rail (getTrackHeaders matches the "트랙 헤더" group), one
    // selected row so verifiedTrackSelected reads AXSelected == true.
    b.setAttribute(headersGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    b.setAttribute(headersGroup, kAXDescriptionAttribute as String, "트랙 헤더")
    b.setChildren(headersGroup, [headerRow])
    b.setAttribute(headerRow, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setAttribute(headerRow, kAXDescriptionAttribute as String, "1개의 ‘Track 1’ 트랙")
    b.setAttribute(headerRow, kAXSelectedAttribute as String, true)

    // Mixer → strip → one empty insert slot (with geometry for the anchor check).
    b.setAttribute(slot, kAXRoleAttribute as String, kAXButtonRole as String)
    b.setAttribute(slot, kAXDescriptionAttribute as String, "오디오 플러그인")
    b.setAttribute(slot, kAXHelpAttribute as String, "오디오 이펙트 슬롯. 오디오 이펙트를 삽입합니다.")
    b.setAttribute(slot, kAXPositionAttribute as String, axPoint(400, 300))
    b.setAttribute(slot, kAXSizeAttribute as String, axSize(70, 18))
    b.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setChildren(strip, [slot])
    b.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    b.setChildren(mixer, [strip])

    b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
    b.setAttribute(window, kAXTitleAttribute as String, "CoordFree425 — Tracks")
    b.setChildren(window, [headersGroup, mixer])
    let stripName = b.element(9050)
    b.setAttribute(stripName, kAXRoleAttribute as String, kAXTextFieldRole as String)
    b.setAttribute(stripName, kAXDescriptionAttribute as String, "이름")
    b.setAttribute(stripName, kAXValueAttribute as String, "Track 1")
    b.setChildren(strip, [stripName, slot])

    let redraw = late1417Editor == .redraw || late1417Editor == .redrawWithPeerEdit
        || late1417Editor == .receiverRedraw || late1417Editor == .peerRedraw
        || late1417Editor == .redrawUndrawnPeer || late1417Editor == .redrawUndrawnPeerRenamed
    let undrawnPeer = late1417Editor == .redrawUndrawnPeer || late1417Editor == .redrawUndrawnPeerRenamed
    let renamedPeer = late1417Editor == .redrawUndrawnPeerRenamed
    let drawPeer: @Sendable (Int, String) -> AXUIElement = { id, name in
        let peer = b.element(id), field = b.element(id + 1)
        b.setRole(peer, kAXLayoutItemRole as String)
        b.setRole(field, kAXTextFieldRole as String)
        b.setAttribute(field, kAXDescriptionAttribute as String, "Name")
        b.setAttribute(field, kAXValueAttribute as String, renamedPeer && id != 9200 ? "Other" : "Peer")
        var children = [field, addOccupiedSlot(b, id + 2, name: undrawnPeer && id == 9200 ? "audio plug-in" : name)]
        if undrawnPeer {
            let slots = [(id == 9200 ? "output" : "Stereo Output", "출력 슬롯. 선택합니다."),
                         (id == 9200 ? "" : "Input 1", "입력 슬롯. 선택합니다."), ("보내기 버튼", "센드 슬롯. 보냅니다.")]
            for (offset, slot) in slots.enumerated() {
                let button = b.element(id + 3 + offset)
                b.setRole(button, kAXButtonRole as String)
                b.setAttribute(button, kAXDescriptionAttribute as String, slot.0)
                b.setAttribute(button, kAXHelpAttribute as String, slot.1)
                children.append(button)
            }
        }
        b.setChildren(peer, children)
        return peer
    }
    if redraw {
        b.setAttribute(window, kAXDocumentAttribute as String, URL(fileURLWithPath: coordFreeExpectedPath).absoluteString)
        b.setChildren(mixer, [strip, drawPeer(9200, "Channel EQ")])
    }

    // Another Mixer may be first in AXWindows; it is not the acquired slot's owner.
    let otherWindow = b.element(9060)
    let otherMixer = b.element(9061)
    b.setAttribute(otherWindow, kAXRoleAttribute as String, kAXWindowRole as String)
    b.setAttribute(otherMixer, kAXRoleAttribute as String, kAXGroupRole as String)
    b.setAttribute(otherMixer, kAXIdentifierAttribute as String, "Mixer")
    b.setChildren(otherWindow, [otherMixer])

    // Slot popup: visible + anchored after the modeled custom slot-open action.
    b.setAttribute(gainItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
    b.setAttribute(gainItem, kAXTitleAttribute as String, "Gain")
    // Live Logic exposes AXEnabled on every menu item in an open chain, so a fixture item without it
    // models a tree that does not occur.
    b.setAttribute(gainItem, kAXEnabledAttribute as String, true as CFTypeRef)
    if let leftoverMenu, let leftoverSearch, let leftoverItem {
        // A pop-up left open by a neighbouring slot. It is a plug-in menu, it is visible, and it sits
        // close enough that the geometric anchor test accepts it for our slot too — so only its
        // having been there BEFORE we actuated distinguishes it from ours.
        b.setAttribute(leftoverSearch, kAXRoleAttribute as String, kAXTextFieldRole as String)
        b.setAttribute(leftoverItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(leftoverItem, kAXTitleAttribute as String, "Gain")
        b.setAttribute(leftoverMenu, kAXRoleAttribute as String, kAXMenuRole as String)
        b.setAttribute(leftoverMenu, kAXPositionAttribute as String, axPoint(400, 290))
        b.setAttribute(leftoverMenu, kAXSizeAttribute as String, axSize(300, 400))
        b.setChildren(leftoverMenu, [leftoverSearch, leftoverItem])
    }
    if let nonTerminalFormatMenu, let nonTerminalFormatEntry, let nonTerminalFormatChild,
       let nonTerminalFormatChildMenu {
        // Every entry carries a real format label, so the submenu passes the format discriminator —
        // but the matching entry owns a menu of its own, i.e. it is a category wearing a format
        // name. Picking it would actuate before any terminal target is known.
        b.setAttribute(nonTerminalFormatChild, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(nonTerminalFormatChild, kAXTitleAttribute as String, "Gain")
        b.setAttribute(nonTerminalFormatChildMenu, kAXRoleAttribute as String, kAXMenuRole as String)
        b.setChildren(nonTerminalFormatChildMenu, [nonTerminalFormatChild])
        b.setAttribute(nonTerminalFormatEntry, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(nonTerminalFormatEntry, kAXTitleAttribute as String, "Mono")
        b.setChildren(nonTerminalFormatEntry, [nonTerminalFormatChildMenu])
        b.setAttribute(nonTerminalFormatMenu, kAXRoleAttribute as String, kAXMenuRole as String)
        b.setChildren(nonTerminalFormatMenu, [nonTerminalFormatEntry])
        b.setChildren(gainItem, [nonTerminalFormatMenu])
    }
    if let nonFormatSubmenu, let nonFormatEntryA, let nonFormatEntryB {
        // Entries a format chooser would never contain; the discriminator must refuse this submenu.
        b.setAttribute(nonFormatEntryA, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(nonFormatEntryA, kAXTitleAttribute as String, "Legacy")
        b.setAttribute(nonFormatEntryB, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(nonFormatEntryB, kAXTitleAttribute as String, "Utility")
        b.setAttribute(nonFormatSubmenu, kAXRoleAttribute as String, kAXMenuRole as String)
        b.setChildren(nonFormatSubmenu, [nonFormatEntryA, nonFormatEntryB])
        b.setChildren(gainItem, [nonFormatSubmenu])
    }
    if let formatLeafItem, let formatMenu {
        b.setAttribute(formatLeafItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(formatLeafItem, kAXEnabledAttribute as String, true as CFTypeRef)
        // Measured live on this Logic build: a plug-in entry's submenu contains only channel-format
        // entries (Gain -> "Mono", "Mono->Stereo"; Compressor and Channel EQ -> "Mono"). The former
        // "Audio Unit" label modelled no real entry and only kept the arbitrary items.first fallback
        // looking justified.
        b.setAttribute(formatLeafItem, kAXTitleAttribute as String, "Mono")
        b.setAttribute(formatMenu, kAXRoleAttribute as String, kAXMenuRole as String)
        b.setChildren(formatMenu, [formatLeafItem])
        b.setChildren(gainItem, [formatMenu])
    }
    b.setAttribute(searchField, kAXRoleAttribute as String, kAXTextFieldRole as String)
    b.setAttribute(popupMenu, kAXRoleAttribute as String, kAXMenuRole as String)
    b.setAttribute(popupMenu, kAXPositionAttribute as String, axPoint(410, 320))
    b.setAttribute(popupMenu, kAXSizeAttribute as String, axSize(240, 420))
    if let nonMatchingLeafItem {
        b.setAttribute(nonMatchingLeafItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(nonMatchingLeafItem, kAXTitleAttribute as String, "Compressor")
        if let nonMatchingFormatMenu, let nonMatchingFormatMono, let nonMatchingFormatMonoToStereo {
            b.setAttribute(nonMatchingFormatMenu, kAXRoleAttribute as String, kAXMenuRole as String)
            b.setAttribute(nonMatchingFormatMono, kAXRoleAttribute as String, kAXMenuItemRole as String)
            b.setAttribute(nonMatchingFormatMono, kAXTitleAttribute as String, "Mono")
            b.setAttribute(nonMatchingFormatMonoToStereo, kAXRoleAttribute as String, kAXMenuItemRole as String)
            b.setAttribute(nonMatchingFormatMonoToStereo, kAXTitleAttribute as String, "Mono->Stereo")
            b.setChildren(nonMatchingFormatMenu, [nonMatchingFormatMono, nonMatchingFormatMonoToStereo])
            b.setChildren(nonMatchingLeafItem, [nonMatchingFormatMenu])
        }
    }
    if let categoryItem, let categoryMenu {
        b.setAttribute(categoryItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setAttribute(categoryItem, kAXTitleAttribute as String, "Utility")
        b.setAttribute(categoryMenu, kAXRoleAttribute as String, kAXMenuRole as String)
        if let formatNamedCategoryItem {
            b.setAttribute(formatNamedCategoryItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
            b.setAttribute(formatNamedCategoryItem, kAXTitleAttribute as String, "Mono")
        }
        // The submenu is already an AX child but has no visible frame. Recursive
        // discovery must read this child directly without actuating the category.
        b.setChildren(categoryMenu, (formatNamedCategoryItem.map { [$0] } ?? []) + [gainItem])
        b.setChildren(categoryItem, [categoryMenu])
        b.setChildren(popupMenu, [searchField] + (nonMatchingLeafItem.map { [$0] } ?? []) + [categoryItem])
    } else {
        b.setChildren(popupMenu, [searchField] + (nonMatchingLeafItem.map { [$0] } ?? []) + [gainItem])
    }

    // App: AXWindows for mainWindow; children so slotPopupMenu's app-descent finds
    // the (top-level) popup menu.
    b.setAttribute(app, kAXWindowsAttribute as String, [window])
    b.setAttribute(app, kAXMainWindowAttribute as String, window)
    // The leftover menu is present from the start: that is what makes it "already open".
    var initialAppChildren: [AXUIElement] = [window]
    if let leftoverMenu { initialAppChildren.append(leftoverMenu) }
    b.setChildren(app, initialAppChildren)

    let slotKey = b.elementID(slot)
    let windowKey = b.elementID(window)
    let leafKey = formatLeafItem.map(b.elementID) ?? b.elementID(gainItem)
    let categoryKey = categoryItem.map(b.elementID)
    let nonMatchingLeafKey = nonMatchingLeafItem.map(b.elementID)
    let nonMatchingFormatLeafKeys = [nonMatchingFormatMono, nonMatchingFormatMonoToStereo]
        .compactMap { $0.map(b.elementID) }
    let formatNamedCategoryKey = formatNamedCategoryItem.map(b.elementID)
    let actions = AXActionRecorder()
    let pickAction = kAXPickAction as String
    // The AX tree can hand back a DIFFERENT element for the same still-empty slot. Anything the
    // driver learned about the old element was
    // never about this one.
    let replacementSlot = b.element(9030)
    let slotReplacer = SlotOccupier {
        b.setAttribute(replacementSlot, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(replacementSlot, kAXDescriptionAttribute as String, "오디오 플러그인")
        b.setAttribute(replacementSlot, kAXHelpAttribute as String, "오디오 이펙트 슬롯. 오디오 이펙트를 삽입합니다.")
        b.setAttribute(replacementSlot, kAXPositionAttribute as String, axPoint(400, 300))
        b.setAttribute(replacementSlot, kAXSizeAttribute as String, axSize(70, 18))
        b.setChildren(strip, [stripName, replacementSlot])
    }

    let slotOccupier = SlotOccupier {
        let bypass = b.element(9021)
        let open = b.element(9022)
        b.setAttribute(slot, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(slot, kAXDescriptionAttribute as String, "Compressor")
        b.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(bypass, kAXDescriptionAttribute as String, "바이패스")
        b.setAttribute(bypass, kAXValueAttribute as String, 0)
        b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(open, kAXDescriptionAttribute as String, "열기")
        b.setChildren(slot, [bypass, open])
    }
    if includeOtherMixerWindow {
        b.setAttribute(app, kAXWindowsAttribute as String, [otherWindow, window])
    }
    let mountGain: @Sendable () -> Void = {
        b.setAttribute(slot, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(slot, kAXDescriptionAttribute as String, "Gain")
        let bypass = b.element(9012)
        let open = b.element(9013)
        b.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(bypass, kAXDescriptionAttribute as String, "바이패스")
        b.setAttribute(bypass, kAXValueAttribute as String, 0)
        b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(open, kAXDescriptionAttribute as String, "열기")
        b.setChildren(slot, [bypass, open])
    }
    // #1417 editor window: title and header are what Logic 13 shows for Gain on "Track 1".
    let editor = b.element(9070), editorClose = b.element(9071)
    let editorBypass = b.element(9072), editorPlugin = b.element(9073), editorTrack = b.element(9074)
    b.setAttribute(editor, kAXRoleAttribute as String, kAXWindowRole as String)
    b.setAttribute(editor, kAXSubroleAttribute as String, kAXDialogSubrole as String)
    b.setAttribute(editor, kAXTitleAttribute as String, "Track 1")
    b.setAttribute(editor, kAXCloseButtonAttribute as String, editorClose)
    b.setAttribute(editorClose, kAXRoleAttribute as String, kAXButtonRole as String)
    b.setAttribute(editorClose, kAXDescriptionAttribute as String, "닫기")
    b.setAttribute(editorClose, kAXWindowAttribute as String, editor)
    b.setAttribute(editorBypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    b.setAttribute(editorBypass, kAXDescriptionAttribute as String, "바이패스")
    b.setAttribute(editorPlugin, kAXRoleAttribute as String, kAXStaticTextRole as String)
    b.setAttribute(editorPlugin, kAXValueAttribute as String, "Gain")
    b.setAttribute(editorTrack, kAXRoleAttribute as String, kAXStaticTextRole as String)
    b.setAttribute(editorTrack, kAXValueAttribute as String, "Track 1")
    b.setChildren(editor, [editorClose, editorBypass, editorPlugin, editorTrack])
    let openEditor: @Sendable () -> Void = { b.setAttribute(app, kAXWindowsAttribute as String, [window, editor]) }
    let pickedAt = MutableBox<Date?>(nil)
    let lateMounted = MutableBox(false)
    let editorClosePresses = MutableBox(0)
    let classifyingMountedSlots = MutableBox(false)
    let groupRoleReads = MutableBox(0)
    let bindingReadFailure = SelectionBindingReadFailure()
    let popupOpened = SlotPopupOpenedState()
    let runtime = b.makeLogicRuntime(
        appElement: app,
        attributeValueHandler: { element, attribute in
            if CFEqual(element, app), attribute == kAXFocusedUIElementAttribute as String {
                if failFirstGroupAtBaseline { missingFirstGroup?.value = true }
                if occupySlotAtBaseline { slotOccupier.occupy() }
            }
            return nil
        },
        attributeValueResultHandler: { element, attribute in
            // The slot classifier tests the same group's empty and occupied roles
            // before enumerating it. Keep the independent header walk readable.
            if missingFirstGroup != nil {
                if CFEqual(element, b.element(9082)), attribute == kAXRoleAttribute as String {
                    groupRoleReads.value += 1
                } else { groupRoleReads.value = 0 }
            }
            if late1417Editor == .mountsLateWithItsEditor, !lateMounted.value,
               let picked = pickedAt.value, Date().timeIntervalSince(picked) > 2.4 {
                lateMounted.value = true
                mountGain()
                openEditor()
            }
            if unreadableSiblingAfterMount, CFEqual(element, slot), attribute == kAXDescriptionAttribute as String,
               b.attributeValue(slot, attribute) as? String == "Gain" {
                classifyingMountedSlots.value = true
            }
            if late1417Editor == .frontEditor, pickedAt.value != nil, !lateMounted.value,
               CFEqual(element, stripName), attribute == kAXValueAttribute as String {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            if postOpenerDrift == .nameReadFailure, popupOpened.isOpened,
               CFEqual(element, stripName), attribute == kAXValueAttribute as String {
                return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
            }
            if failBindingReadOnceAfterSelection,
               CFEqual(element, stripName), attribute == kAXValueAttribute as String,
               bindingReadFailure.consume() {
                return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
            }
            return nil
        },
        childrenHandler: { element in
            // The optional reader flattens the failed read to an empty group.
            if missingFirstGroup?.value == true, CFEqual(element, b.element(9082)) {
                failedGroupReads.value += 1
                return []
            }
            return unreadableSiblingAfterMount && CFEqual(element, b.element(9083)) ? [] : nil
        },
        childrenResultHandler: { element in
            // Fail slot classification, not the separate Track Headers walk over the window.
            if CFEqual(element, strip) { classifyingMountedSlots.value = false }
            if (missingFirstGroup?.value == true && groupRoleReads.value >= 2 && CFEqual(element, b.element(9082))) ||
                (classifyingMountedSlots.value && CFEqual(element, b.element(9083))) {
                failedGroupReads.value += 1
                return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
            }
            return nil
        },
        setAttributeHandler: { element, attribute, value in
            actions.recordAttributeWrite(
                elementID: b.elementID(element), attribute: attribute,
                popupWasOpen: popupOpened.isOpened
            )
            if CFEqual(element, headersGroup), attribute == kAXSelectedChildrenAttribute as String,
               let selectedHeaders = value as? [AXUIElement], selectedHeaders.count == 1,
               CFEqual(selectedHeaders[0], headerRow) {
                bindingReadFailure.markSelected()
            }
            return true
        },
        performActionHandler: { element, action in
            let elementID = b.elementID(element)
            actions.record(elementID: elementID, action: action)
            if CFEqual(element, editorClose), action == kAXPressAction as String {
                editorClosePresses.value += 1
                if late1417Editor == .slotLostOnClose { b.setChildren(strip, [stripName]) }
                b.setAttribute(app, kAXWindowsAttribute as String, [window])
                return true
            }
            if CFEqual(element, headerRow), action == kAXPressAction as String {
                bindingReadFailure.markSelected()
            }
            if late1417Editor == .frontEditor, pickedAt.value != nil,
               elementID == windowKey, action == (kAXRaiseAction as String) {
                lateMounted.value = true
                b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            }
            if late1417Editor == .visibleWhenMixerRaised, pickedAt.value != nil,
               elementID == windowKey, action == (kAXRaiseAction as String) {
                mountGain()
            }
            if occupySlotOnWindowRaise,
               elementID == windowKey,
               action == (kAXRaiseAction as String) {
                slotOccupier.occupy()
            }
            if elementID == slotKey, action == kAXPressAction as String {
                // These changes occur strictly AFTER the final
                // pre-press binding/empty-slot checks, while the popup remains readable.
                popupOpened.markOpened()
                switch postOpenerDrift {
                case .occupiedSlot: slotOccupier.occupy()
                case .replacementSlot: slotReplacer.occupy()
                case .nameReadFailure, .none: break
                }
                if popupAppearsAfterSlotOpen {
                    b.setChildren(app, leftoverMenu.map { [window, $0, popupMenu] } ?? [window, popupMenu])
                }
                return slotOpenResult
            }
            if elementID == leafKey, action == pickAction {
                missingFirstGroup?.value = true
                if mountGainOnLeafPick { mountGain() }
                if late1417Editor != nil { pickedAt.value = Date() }
                if redraw {
                    let fresh = b.element(9210), field = b.element(9211)
                    b.setRole(fresh, kAXLayoutItemRole as String)
                    b.setRole(field, kAXTextFieldRole as String)
                    b.setAttribute(field, kAXDescriptionAttribute as String, "Name")
                    b.setAttribute(field, kAXValueAttribute as String, "Track 1")
                    b.setChildren(fresh, [field, addOccupiedSlot(b, 9212, name: "Gain")])
                    let peer = late1417Editor == .receiverRedraw ? b.element(9200)
                        : drawPeer(9220, late1417Editor == .redrawWithPeerEdit ? "Compressor" : "Channel EQ")
                    if late1417Editor == .peerRedraw {
                        b.setChildren(strip, [stripName, addOccupiedSlot(b, 9232, name: "Gain")])
                        b.setChildren(mixer, [strip, peer])
                    } else { b.setChildren(mixer, [fresh, peer]) }
                    openEditor()
                }
                if late1417Editor == .frontEditor {
                    b.setAttribute(editor, kAXModalAttribute as String, false)
                    b.setAttribute(app, kAXWindowsAttribute as String, [editor, window])
                    b.setAttribute(app, kAXFocusedWindowAttribute as String, editor)
                }
                if late1417Editor == .foreignEditorWithoutMount || late1417Editor == .visibleWhenMixerRaised
                    || late1417Editor == .slotLostOnClose { openEditor() }
                return leafPickResult
            }
            return true
        }
    )
    return SlotPopupInsertFixture(
        builder: b,
        runtime: runtime,
        ownerWindowID: b.elementID(window),
        otherWindowID: b.elementID(otherWindow),
        trackHeadersGroupID: b.elementID(headersGroup),
        slotItemID: slotKey,
        categoryItemID: categoryKey,
        nonMatchingLeafItemID: nonMatchingLeafKey,
        nonMatchingFormatLeafItemIDs: nonMatchingFormatLeafKeys,
        formatNamedCategoryItemID: formatNamedCategoryKey,
        leafItemID: leafKey,
        actions: actions,
        selectionBindingReadFailure: bindingReadFailure,
        slotOccupier: slotOccupier,
        nonFormatSubmenuItemIDs: [nonFormatEntryA, nonFormatEntryB].compactMap { $0 }.map(b.elementID),
        nonTerminalFormatEntryID: nonTerminalFormatEntry.map(b.elementID),
        searchFieldID: b.elementID(searchField),
        leftoverMenuItemID: leftoverItem.map(b.elementID),
        editorClosePresses: editorClosePresses
    )
}

private func runRealInsert(runtime: AXLogicProElements.Runtime, insert: Int = 0) async -> [String: Any] {
    let result = await AccessibilityChannel.defaultInsertVerified(
        params: [
            "track": "0", "insert": String(insert), "plugin": "Gain",
            "mode": "duplicate_applyback", "project_expected_path": coordFreeExpectedPath,
        ],
        runtime: runtime,
        frontDocumentPath: { coordFreeExpectedPath }
    )
    return try! JSONSerialization.jsonObject(with: result.message.data(using: .utf8)!) as! [String: Any]
}

// R1108-02: exercise the real wrong-slot outcome handling and production rollback
// inventory reader. Only the insert's mount and the Undo action are modeled, not
// the rollback verdict. The original Mixer stays attached throughout.
@Test(arguments: [false, true])
func testPlugin1108WrongSlotRollbackVerifiesOriginalMixerDespiteGlobalSwitch(_ undoRemovesOriginal: Bool) async throws {
    let fixture = makeSlotPopupInsertFixture()
    let b = fixture.builder
    let window = b.element(9001)
    let headers = b.element(9002)
    let originalMixer = b.element(9004)
    let originalStrip = b.element(9005)
    let originalName = b.element(9050)
    let originalEmptySlot = b.element(9006)
    let stray = addOccupiedSlot(b, 9080, name: "Gain")
    b.setAttribute(stray, kAXPositionAttribute as String, axPoint(400, 320))
    b.setAttribute(stray, kAXSizeAttribute as String, axSize(70, 18))

    // This second representation describes the same track but never reports the stray.
    // Its legacy identifier makes global discovery prefer it once the driver attaches it.
    let otherMixer = b.element(9070)
    let otherStrip = b.element(9071)
    let otherName = b.element(9072)
    b.setAttribute(otherMixer, kAXRoleAttribute as String, kAXGroupRole as String)
    b.setAttribute(otherMixer, kAXIdentifierAttribute as String, "Mixer")
    b.setAttribute(otherStrip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setAttribute(otherName, kAXRoleAttribute as String, kAXTextFieldRole as String)
    b.setAttribute(otherName, kAXDescriptionAttribute as String, "이름")
    b.setAttribute(otherName, kAXValueAttribute as String, "Track 1")
    b.setChildren(otherStrip, [otherName] + framedRows(b, [addEmptySlot(b, 9073), addEmptySlot(b, 9074)]))
    b.setChildren(otherMixer, [otherStrip])
    let initialMixer = try #require(AXLogicProElements.getMixerArea(runtime: fixture.runtime))
    #expect(CFEqual(initialMixer, originalMixer))

    let driver: AccessibilityChannel.PluginInsertDriver = { _, _, pluginID, _, _ in
        b.setChildren(originalStrip, [originalName, originalEmptySlot, stray])
        b.setChildren(window, [headers, originalMixer, otherMixer])
        return (.mounted(slot: 1, pluginID: pluginID, observedName: "Gain"), [:])
    }
    let undoCalls = ClickCounter()
    let rollback: AccessibilityChannel.PluginInsertRollback = { track, pluginID, slot, runtime in
        return await AccessibilityChannel.verifiedUndoPluginInsert(
            track: track, strayPluginID: pluginID, straySlot: slot,
            runtime: runtime, undo: { _ in
                undoCalls.bump()
                if undoRemovesOriginal {
                    b.setChildren(originalStrip, [originalName, originalEmptySlot])
                }
                return .pressed
            }
        )
    }
    let obj = await runInsert(insertParams(path: coordFreeExpectedPath), runtime: fixture.runtime,
                              frontDoc: coordFreeExpectedPath, driver: driver, rollback: rollback)
    let globallyDiscovered = try #require(AXLogicProElements.getMixerArea(runtime: fixture.runtime))
    #expect(CFEqual(globallyDiscovered, otherMixer))
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "insert_landed_at_different_slot")
    let rollbackAttempted = try #require(obj["rollback_attempted"] as? Bool)
    let rollbackSucceeded = try #require(obj["rollback_succeeded"] as? Bool)
    #expect(rollbackAttempted)
    if undoRemovesOriginal {
        #expect(rollbackSucceeded)
    } else {
        #expect(!rollbackSucceeded,
                "the other Mixer's empty inventory cannot certify removal from the acquired Mixer")
    }
    #expect(undoCalls.count == 1)
    let remaining = try #require(AXLogicProElements.audioPluginInsertSlots(in: originalStrip, runtime: fixture.runtime.ax))
    let stillMounted = remaining.contains { $0.name == "Gain" }
    if undoRemovesOriginal { #expect(!stillMounted) } else { #expect(stillMounted) }
    if !undoRemovesOriginal {
        let recoveryAction = try #require(obj["recovery_action"] as? String)
        #expect(recoveryAction.contains("the one rollback attempt ended"))
        #expect(recoveryAction.contains("removal of the partial effect was not confirmed"))
        #expect(!recoveryAction.contains("observed partial effect remains"))
        #expect(recoveryAction.contains("operation terminated with no further writes"))
        #expect(!recoveryAction.lowercased().contains("manually"))
    }
}

// R1108-03: every mode changes only after the slot press.
// Direct, direct-format and recursive-format paths must all guard terminal AXPick.
@Test(arguments: ["direct", "format", "recursive_format"],
      [PostOpenerDrift.nameReadFailure, .occupiedSlot, .replacementSlot])
private func testPlugin1108PostOpenerDriftRefusesTerminalPick(_ branch: String, _ drift: PostOpenerDrift) async throws {
    let fixture = makeSlotPopupInsertFixture(
        includeCategory: branch == "recursive_format",
        includeFormatLeaf: branch != "direct",
        mountGainOnLeafPick: true,
        postOpenerDrift: drift
    )
    let obj = await runRealInsert(runtime: fixture.runtime)
    #expect(fixture.actions.count(elementID: fixture.slotItemID, action: kAXPressAction as String) == 1,
            "the mutation must occur after—not instead of—the popup opener")
    #expect(fixture.actions.calls.filter { $0.action == kAXPickAction as String }.isEmpty,
            "no plug-in or terminal format leaf may be picked after target drift")
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "insert_setup_failed")
    #expect(obj["setup_stage"] as? String == "target_slot_changed_before_plugin_commit")
    let writeAttempted = try #require(obj["write_attempted"] as? Bool)
    let safeToRetry = try #require(obj["safe_to_retry"] as? Bool)
    #expect(writeAttempted, "the opener already dispatched")
    #expect(!safeToRetry, "changed ownership/occupancy requires a fresh target check")
    if let category = fixture.categoryItemID { #expect(!fixture.actions.touched(elementID: category)) }
}

@Test(arguments: ["direct", "format", "recursive_format"])
func testPlugin1108StablePostOpenerTargetStillPicksAndCertifies(_ branch: String) async throws {
    let fixture = makeSlotPopupInsertFixture(
        includeCategory: branch == "recursive_format",
        includeFormatLeaf: branch != "direct",
        mountGainOnLeafPick: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)
    #expect(obj["state"] as? String == "A")
    #expect(fixture.actions.count(elementID: fixture.slotItemID, action: kAXPressAction as String) == 1)
    #expect(fixture.actions.count(elementID: fixture.leafItemID, action: kAXPickAction as String) == 1)
    #expect(fixture.actions.calls.filter { $0.action == kAXPickAction as String }.count == 1)
    let trace = try #require(obj["select_trace"] as? [String: Any])
    #expect(trace["winning_strategy"] as? String == (branch == "recursive_format"
        ? "slot_popup_recursive_exact_leaf" : "slot_popup_direct_exact_leaf"))
    if let category = fixture.categoryItemID { #expect(!fixture.actions.touched(elementID: category)) }
}

@Test(arguments: [nil, .nameReadFailure, .occupiedSlot, .replacementSlot] as [PostOpenerDrift?])
private func testPlugin1108TerminalGuardReportsOnlyItsObservedSlotFacts(_ drift: PostOpenerDrift?) async throws {
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, postOpenerDrift: drift)
    let obj = await runRealInsert(runtime: fixture.runtime)
    let trace = try #require(obj["select_trace"] as? [String: Any])
    let resolved = try #require(trace["slot_commit_target_resolved"] as? Bool)
    if drift == .nameReadFailure {
        #expect(!resolved)
        #expect(trace["slot_commit_failure_stage"] as? String == "strip_name_unavailable/-25204")
        #expect(trace["slot_commit_empty_observed"] == nil)
        #expect(trace["slot_commit_same_physical_element"] == nil)
        #expect(trace["slot_commit_read_status"] == nil)
    } else {
        #expect(resolved)
        #expect(trace["slot_commit_failure_stage"] == nil)
        let empty = try #require(trace["slot_commit_empty_observed"] as? Bool)
        let sameElement = try #require(trace["slot_commit_same_physical_element"] as? Bool)
        #expect(trace["slot_commit_read_status"] as? String == (drift == .occupiedSlot ? "ok" : "empty"))
        if drift == .occupiedSlot { #expect(!empty) } else { #expect(empty) }
        if drift == .replacementSlot { #expect(!sameElement) } else { #expect(sameElement) }
    }
}

@Test func testPlugin1107InsertWaitsForSameBindingAfterTransientSelectionRead() async throws {
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, failBindingReadOnceAfterSelection: true)
    let obj = await runRealInsert(runtime: fixture.runtime)
    #expect(obj["state"] as? String == "A")
    let trace = try #require(obj["select_trace"] as? [String: Any])
    let bindingStable = try #require(trace["target_binding_stable_after_selection"] as? Bool)
    #expect(bindingStable)
    #expect(fixture.selectionBindingReadFailure.wasConsumed)
}

@Test func testPlugin1107InsertRaisesAcquiredMixerWindowNotAnotherMixer() async throws {
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, includeOtherMixerWindow: true)
    let obj = await runRealInsert(runtime: fixture.runtime)
    #expect(obj["state"] as? String == "A")
    #expect(fixture.actions.contains(elementID: fixture.ownerWindowID, action: kAXRaiseAction as String))
    #expect(!fixture.actions.contains(elementID: fixture.otherWindowID, action: kAXRaiseAction as String),
            "global discovery of another Mixer must not redirect the acquired slot's foreground window")
}

@Test func testPlugin425SlotPressErrorProceedsWhenPopupIsObserved() async throws {
    let fixture = makeSlotPopupInsertFixture(
        slotOpenResult: false, mountGainOnLeafPick: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "A")
    #expect(fixture.actions.contains(elementID: fixture.slotItemID, action: kAXPressAction as String))
}

@Test func testPlugin425SlotOpenSuccessFailsClosedWhenPopupIsNotObserved() async throws {
    let fixture = makeSlotPopupInsertFixture(popupAppearsAfterSlotOpen: false)
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "C")
    let stage = try #require(obj["setup_stage"] as? String)
    #expect(stage == "slot_popup_menu_not_found")
    #expect(fixture.actions.contains(elementID: fixture.slotItemID, action: kAXPressAction as String))
}

@Test func testPlugin425AttachedCategoryDiscoveryDoesNotNeedCategoryPick() async throws {
    let fixture = makeSlotPopupInsertFixture(
        includeCategory: true,
        mountGainOnLeafPick: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "A")
    let categoryID = try #require(fixture.categoryItemID)
    #expect(!fixture.actions.touched(elementID: categoryID))
    #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
    let trace = try #require(obj["select_trace"] as? [String: Any])
    let strategy = try #require(trace["winning_strategy"] as? String)
    #expect(strategy == "slot_popup_recursive_exact_leaf")
    let leafSelectCoordFree = try #require(trace["leaf_select_coord_free"] as? Bool)
    #expect(leafSelectCoordFree)
}

@Test func testPlugin425FailsClosedWhenTargetSlotBecomesOccupiedBeforeActuation() async throws {
    let fixture = makeSlotPopupInsertFixture(
        mountGainOnLeafPick: true,
        occupySlotOnWindowRaise: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "C")
    let error = try #require(obj["error"] as? String)
    #expect(error == "insert_setup_failed")
    let stage = try #require(obj["setup_stage"] as? String)
    #expect(stage == "target_slot_no_longer_empty")
    let writeAttempted = try #require(obj["write_attempted"] as? Bool)
    #expect(!writeAttempted)
    #expect(!fixture.actions.touched(elementID: fixture.slotItemID))
    #expect(!fixture.actions.touched(elementID: fixture.leafItemID))
}

@Test func testPlugin425RecursiveWalkOnlyPicksExactLeaf() async throws {
    let fixture = makeSlotPopupInsertFixture(
        includeCategory: true,
        includeNonMatchingLeaf: true,
        mountGainOnLeafPick: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "A")
    let categoryID = try #require(fixture.categoryItemID)
    let nonMatchingLeafID = try #require(fixture.nonMatchingLeafItemID)
    #expect(!fixture.actions.touched(elementID: categoryID))
    #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
    #expect(!fixture.actions.touched(elementID: nonMatchingLeafID))
}

@Test func testPlugin425RecursiveWalkSkipsNonMatchingFormatLeafWithoutActuation() async throws {
    let fixture = makeSlotPopupInsertFixture(
        includeCategory: true,
        includeNonMatchingLeaf: true,
        includeNonMatchingLeafFormatMenu: true,
        mountGainOnLeafPick: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "A")
    let categoryID = try #require(fixture.categoryItemID)
    let nonMatchingLeafID = try #require(fixture.nonMatchingLeafItemID)
    #expect(!fixture.actions.touched(elementID: categoryID))
    #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
    #expect(!fixture.actions.touched(elementID: nonMatchingLeafID))
    for formatLeafID in fixture.nonMatchingFormatLeafItemIDs {
        #expect(!fixture.actions.touched(elementID: formatLeafID))
    }
}

@Test func testPlugin425RecursiveWalkDescendsPastFormatNamedCategoryEntryWithoutActuation() async throws {
    let fixture = makeSlotPopupInsertFixture(
        includeCategory: true,
        includeFormatNamedCategoryEntry: true,
        mountGainOnLeafPick: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "A")
    let categoryID = try #require(fixture.categoryItemID)
    let formatNamedCategoryID = try #require(fixture.formatNamedCategoryItemID)
    #expect(!fixture.actions.touched(elementID: categoryID))
    #expect(!fixture.actions.touched(elementID: formatNamedCategoryID))
    #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
}

@Test func testPlugin425LeafPickFailureProceedsWhenInventoryDiffIsObserved() async throws {
    let fixture = makeSlotPopupInsertFixture(
        includeCategory: true,
        includeFormatLeaf: true,
        leafPickResult: false,
        mountGainOnLeafPick: true
    )
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "A")
    let verified = try #require(obj["verified"] as? Bool)
    #expect(verified)
    #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
}

@Test func testPlugin425LeafPickSuccessWithoutInventoryDiffFailsClosed() async throws {
    let fixture = makeSlotPopupInsertFixture(leafPickResult: true)
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "B")
    let error = try #require(obj["reason"] as? String)
    #expect(error == "readback_unavailable")
    #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
    let verified = try #require(obj["verified"] as? Bool)
    #expect(!verified)
}

// #1417 — Logic 13 (ko-KR) mounted a Compressor after the 2 s post-pick poll gave up, and the
// timeout reply left its editor open. A late mount at the exact target slot is now confirmed by a
// second poll and its editor closed; with no mount, an editor that appears is not this insert's.
@Test func testPlugin1417LateMountAtTheTargetSlotIsConfirmedAndItsEditorClosed() async throws {
    let fixture = makeSlotPopupInsertFixture(leafPickResult: true, late1417Editor: .mountsLateWithItsEditor)
    let obj = await runRealInsert(runtime: fixture.runtime)

    #expect(try #require(obj["state"] as? String) == "A")
    let trace = try #require(obj["select_trace"] as? [String: Any])
    let lateObserved = try #require(trace["late_mount_poll_observed"] as? Bool)
    #expect(lateObserved)
    #expect(fixture.editorClosePresses.value == 1)
}

@Test(arguments: ["mixer", "document", "description", "replacedStrip"])
func testIssue862LegacyReadbackStaysWithTheAcquiredMixer(_ change: String) async throws {
    let fixture = makeSlotPopupInsertFixture()
    let b = fixture.builder, picked = MutableBox(0)
    let window = b.element(9001), mixer = b.element(9004), strip = b.element(9005)
    b.setAttribute(strip, kAXDescriptionAttribute as String, "Original strip")
    b.setAttribute(window, kAXDocumentAttribute as String, "file:///Original.logicx")
    let result = await AccessibilityChannel.defaultInsertPlugin(
        params: ["track": "0", "slot": "0", "plugin": "Gain"], runtime: fixture.runtime,
        selectPlugin: { _, app, _, _ in
            picked.value += 1
            let current = change == "mixer" ? b.element(9061) : mixer
            let main = change == "mixer" ? b.element(9060) : window
            if change == "document" { b.setAttribute(window, kAXDocumentAttribute as String, "file:///Other.logicx") }
            let replacement = b.element(9080), name = b.element(9081)
            b.setRole(replacement, kAXLayoutItemRole as String)
            let renamed = change == "description" || change == "mixer"
            b.setAttribute(replacement, kAXDescriptionAttribute as String, renamed ? "Other strip" : "Original strip")
            b.setRole(name, kAXTextFieldRole as String)
            b.setAttribute(name, kAXDescriptionAttribute as String, "이름")
            b.setAttribute(name, kAXValueAttribute as String, change == "description" ? "Other strip" : "Track 1")
            b.setChildren(replacement, [name, addOccupiedSlot(b, 9082, name: "Gain")])
            b.setChildren(current, [replacement])
            b.setAttribute(app, kAXMainWindowAttribute as String, main)
            b.setAttribute(app, kAXWindowsAttribute as String, [main, b.element(9070)])
            return .selected(.pressed(leaf: "Stereo"))
        }, rollback: { _ in Issue.record("No global undo after a target change"); return .refused("test") }, readbackTimeoutMs: 40)
    let receipt = try #require(sharedJSONObject(result.message))
    #expect(picked.value == 1)
    #expect(fixture.editorClosePresses.value == (change == "replacedStrip" ? 1 : 0))
    if change == "replacedStrip" {
        #expect(receipt["state"] as? String == "A")
        #expect(receipt["inverse"] != nil)
    } else {
        #expect(receipt["inverse"] == nil)
        if change != "description" { #expect(receipt["state"] as? String != "A") }
    }
}

@Test(arguments: ["preflight", "actuation", "readback"], ["legacy", "verified"])
func testIssue862FailedEarlierGroupCannotShiftTheTarget(_ phase: String, _ route: String) async throws {
    let fault = MutableBox(phase == "preflight"), failures = MutableBox(0)
    let f = makeSlotPopupInsertFixture(missingFirstGroup: fault,
        failFirstGroupAtBaseline: phase == "actuation", failedGroupReads: failures)
    let b = f.builder, slot = b.element(9006), picked = MutableBox(0)
    let first = addOccupiedSlot(b, 9082, name: "Compressor"), last = addOccupiedSlot(b, 9083, name: "Gain")
    // A failed row before the target shifts it. After it, the same failure
    // leaves the requested handle unchanged but still invalidates actuation.
    let before = phase == "actuation" ? last : first, after = phase == "actuation" ? first : last
    for (element, y) in [(before, 280), (after, 320)] {
        b.setAttribute(element, kAXPositionAttribute as String, axPoint(400, CGFloat(y)))
        b.setAttribute(element, kAXSizeAttribute as String, axSize(70, 18))
    }
    b.setChildren(b.element(9005), [b.element(9050), before, slot, after])
    let requested = phase == "preflight" ? 0 : 1
    let receipt: [String: Any]
    if route == "legacy" {
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: ["track": "0", "slot": String(requested), "plugin": "Gain"], runtime: f.runtime,
            selectPlugin: { _, _, _, _ in
                picked.value += 1
                #expect(phase == "readback")
                #expect(!fault.value)
                fault.value = true
                return .selected(.pressed(leaf: "Stereo"))
            }, rollback: { _ in Issue.record("Partial inventory cannot authorize undo"); return .refused("test") },
            readbackTimeoutMs: 40)
        receipt = try #require(sharedJSONObject(result.message))
        #expect(picked.value == (phase == "readback" ? 1 : 0))
    } else {
        receipt = await runRealInsert(runtime: f.runtime, insert: requested)
        let didPick = f.actions.contains(elementID: f.leafItemID, action: kAXPickAction as String)
        if phase == "readback" { #expect(didPick) }
        else { #expect(!didPick) }
    }
    #expect(failures.value > 0)
    #expect(receipt["state"] as? String != "A")
    #expect(receipt["inverse"] == nil)
    #expect(f.editorClosePresses.value == 0)
    if phase != "readback" { #expect(!f.actions.touched(elementID: f.slotItemID)) }
    #expect(AXHelpers.getRole(slot, runtime: f.runtime.ax) == kAXButtonRole as String)
}

@Test(arguments: ["strip", "opaque", "instance", "unreadable"], ["legacy", "immediate", "late"])
func testIssue862AmbiguousStripCannotAuthorizePostInsertCleanup(_ collision: String, _ route: String) async throws {
    let failures = MutableBox(0)
    let fixture = makeSlotPopupInsertFixture(
        leafPickResult: true, mountGainOnLeafPick: route == "immediate",
        late1417Editor: route == "late" ? .mountsLateWithItsEditor : .foreignEditorWithoutMount,
        unreadableSiblingAfterMount: collision == "unreadable", failedGroupReads: failures
    )
    let b = fixture.builder
    let strip = b.element(9005)
    b.setAttribute(strip, kAXDescriptionAttribute as String, "Track 1")
    if collision == "strip" || collision == "opaque" {
        let sibling = b.element(9080)
        let label = b.element(9081)
        b.setRole(sibling, kAXLayoutItemRole as String)
        b.setAttribute(sibling, kAXDescriptionAttribute as String, collision == "opaque" ? "1008 40 1" : " Track 1 ")
        b.setRole(label, kAXTextFieldRole as String)
        b.setAttribute(label, kAXDescriptionAttribute as String, "이름")
        b.setAttribute(label, kAXValueAttribute as String, " Track 1 ")
        b.setChildren(sibling, [label, addOccupiedSlot(b, 9082, name: "Gain")])
        b.setChildren(b.element(9004), [strip, sibling])
    } else {
        let second = addOccupiedSlot(b, 9083, name: "Gain")
        b.setAttribute(second, kAXPositionAttribute as String, axPoint(400, 320))
        b.setAttribute(second, kAXSizeAttribute as String, axSize(70, 18))
        b.setChildren(strip, [b.element(9050), b.element(9006), second])
    }

    let receipt: [String: Any]
    if route == "legacy" {
        let result = await AccessibilityChannel.defaultInsertPlugin(
            params: ["track": "0", "slot": "0", "plugin": "Gain"], runtime: fixture.runtime,
            selectPlugin: { _, app, _, _ in
                fixture.slotOccupier.occupy()
                b.setAttribute(b.element(9006), kAXDescriptionAttribute as String, "Gain")
                b.setAttribute(app, kAXWindowsAttribute as String, [b.element(9001), b.element(9070)])
                return .selected(.pressed(leaf: "Stereo"))
            }
        )
        receipt = try #require(sharedJSONObject(result.message))
        #expect(receipt["state"] as? String == (collision == "unreadable" ? "B" : "A"))
    } else {
        let result = await runRealInsert(runtime: fixture.runtime)
        #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
        #expect(result["state"] as? String == (collision == "unreadable" ? "B" : "A"))
        receipt = try #require(result["select_trace"] as? [String: Any])
    }
    #expect(b.attributeValue(b.element(9006), kAXDescriptionAttribute as String) as? String == "Gain")
    #expect(fixture.editorClosePresses.value == 0)
    if collision == "unreadable" {
        #expect(failures.value > 0)
        if let cleanup = receipt["post_insert_editor_cleanup_observed"] {
            #expect(!(try #require(cleanup as? Bool)))
        }
    } else {
        #expect(!(try #require(receipt["post_insert_editor_cleanup_observed"] as? Bool)))
    }
    let attempted = receipt["post_insert_focus_restore_attempted"] as? Bool ?? false
    #expect(!attempted)
}

@Test(arguments: [false, true])
func testIssue862LegacyCleanupUsesNameFieldAndRecognizesChannelEQAlias(_ hasAlias: Bool) async throws {
    let fixture = makeSlotPopupInsertFixture()
    let b = fixture.builder
    let strip = b.element(9005)
    b.setAttribute(strip, kAXDescriptionAttribute as String, "1008 40 1")
    if hasAlias {
        let other = addOccupiedSlot(b, 9083, name: "ChannelEQ")
        b.setAttribute(other, kAXPositionAttribute as String, axPoint(400, 320))
        b.setAttribute(other, kAXSizeAttribute as String, axSize(70, 18))
        b.setChildren(strip, [b.element(9050), b.element(9006), other])
    }
    let result = await AccessibilityChannel.defaultInsertPlugin(
        params: ["track": "0", "slot": "0", "plugin": "Channel EQ"], runtime: fixture.runtime,
        selectPlugin: { _, app, _, _ in
            fixture.slotOccupier.occupy()
            b.setAttribute(b.element(9006), kAXDescriptionAttribute as String, "Channel EQ")
            b.setAttribute(b.element(9073), kAXValueAttribute as String, "Channel EQ")
            b.setAttribute(app, kAXWindowsAttribute as String, [b.element(9001), b.element(9070)])
            return .selected(.pressed(leaf: "Stereo"))
        }
    )
    let receipt = try #require(sharedJSONObject(result.message))
    #expect(receipt["state"] as? String == "A")
    #expect(fixture.editorClosePresses.value == (hasAlias ? 0 : 1))
    if hasAlias {
        #expect(!(try #require(receipt["post_insert_editor_cleanup_observed"] as? Bool)))
        #expect(receipt["post_insert_focus_restore_attempted"] == nil)
    }
}

@Test(arguments: [false, true])
func testPlugin1417AllStripsRedrawnAfterPick(peerChanged: Bool) async throws {
    let f = makeSlotPopupInsertFixture(late1417Editor: peerChanged ? .redrawWithPeerEdit : .redraw)
    let result = await runRealInsert(runtime: f.runtime)
    #expect(result["state"] as? String == (peerChanged ? "B" : "A"), "\(result)")
    #expect(f.editorClosePresses.value == (peerChanged ? 0 : 1))
    if peerChanged {
        let trace = try #require(result["select_trace"] as? [String: Any])
        #expect(trace["mount_last_refusal"] as? String == "chains[1]")
    }
}

@Test(arguments: [false, true])
func testPlugin291UndrawnPeerDoesNotSpoilAnInsert(renamed: Bool) async throws {
    let f = makeSlotPopupInsertFixture(late1417Editor: renamed ? .redrawUndrawnPeerRenamed : .redrawUndrawnPeer)
    let result = await runRealInsert(runtime: f.runtime)
    #expect(result["state"] as? String == (renamed ? "B" : "A"), "\(result)")
    let trace = try #require(result["select_trace"] as? [String: Any])
    let readable = try #require(trace["redraw_baseline_readable"] as? Bool)
    #expect(readable, "\(trace["redraw_baseline_refusal"] ?? "")")
    if renamed { #expect(trace["mount_last_refusal"] as? String == "routes[1].name") }
}

@Test(arguments: [false, true])
func testPlugin1417EitherStripMayRedrawAlone(peerOnly: Bool) async throws {
    let f = makeSlotPopupInsertFixture(late1417Editor: peerOnly ? .peerRedraw : .receiverRedraw)
    let result = await runRealInsert(runtime: f.runtime)
    #expect(result["state"] as? String == "A", "\(result)")
    #expect(f.editorClosePresses.value == 1)
}

@Test func testPlugin1417LostSlotAfterClosingEditorCannotVerifyInsert() async throws {
    let f = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, late1417Editor: .slotLostOnClose)
    let result = await runRealInsert(runtime: f.runtime)
    #expect(f.editorClosePresses.value == 1)
    #expect(result["state"] as? String == "B")
    let writeAttempted = try #require(result["write_attempted"] as? Bool)
    #expect(writeAttempted)
    let safeToRetry = try #require(result["safe_to_retry"] as? Bool)
    #expect(!safeToRetry)
}

@Test func testPlugin1417VisibleMixerWithMainAndFocusedEditorNeedsNoMenu() async throws {
    let f = makeSlotPopupInsertFixture()
    let b = f.builder, app = b.element(9000), project = b.element(9001), editor = b.element(9070)
    b.setAttribute(project, kAXTitleAttribute as String, "QualFixtureR11.logicx - 트랙")
    b.setAttribute(project, kAXDocumentAttribute as String, "file:///tmp/QualFixtureR11.logicx")
    b.setAttribute(editor, kAXModalAttribute as String, false)
    b.setAttribute(app, kAXWindowsAttribute as String, [editor, project])
    b.setAttribute(app, kAXMainWindowAttribute as String, editor)
    b.setAttribute(app, kAXFocusedWindowAttribute as String, editor)
    let mixer = try #require(AXLogicProElements.getMixerArea(runtime: f.runtime))
    #expect(CFEqual(mixer, b.element(9004)))
    let result = await OperationTraceContext.$current.withValue(OperationTraceContext(mutationGateAcquired: true)) {
        await AccessibilityChannel.defaultSetMixerVisibility(params: ["visible": "true"], runtime: f.runtime)
    }
    let body = try #require(sharedJSONObject(result.message))
    #expect(body["state"] as? String == "A", "\(body)")
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    #expect(!writeAttempted)
    #expect(f.editorClosePresses.value == 0)
}

@Test func testPlugin1417FrontDialogDoesNotRequireReadableStripToRaiseProject() async throws {
    let f = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, late1417Editor: .frontEditor)
    let result = await runRealInsert(runtime: f.runtime)
    #expect(result["state"] as? String == "A", "\(result)")
    #expect(f.editorClosePresses.value == 1)
    let lateMountMixerRaised = try #require((result["select_trace"] as? [String: Any])?["late_mount_mixer_raised"] as? Bool)
    #expect(lateMountMixerRaised)
}

@Test func testPlugin1417MixerBehindEditorShowsMountAfterRaise() async throws {
    let fixture = makeSlotPopupInsertFixture(leafPickResult: true, late1417Editor: .visibleWhenMixerRaised)
    let obj = await runRealInsert(runtime: fixture.runtime)
    #expect(obj["state"] as? String == "A", "\(obj)")
    #expect(fixture.editorClosePresses.value == 1)
}

@Test func testPlugin1417TimeoutWithoutAMountClosesNoEditorAndReportsIt() async throws {
    let fixture = makeSlotPopupInsertFixture(leafPickResult: true, late1417Editor: .foreignEditorWithoutMount)
    let obj = await runRealInsert(runtime: fixture.runtime)

    #expect(try #require(obj["reason"] as? String) == "readback_unavailable")
    #expect(fixture.editorClosePresses.value == 0)
    let trace = try #require(obj["select_trace"] as? [String: Any])
    let safeToRetry = try #require(obj["safe_to_retry"] as? Bool)
    #expect(!safeToRetry)
    #expect(try #require(trace["post_insert_editor_cleanup_reason"] as? String) == "mount_not_observed")
    #expect(try #require(trace["post_insert_new_windows_left_open"] as? Int) == 1)
}

@Test func testPlugin425NeverNavigatesAPopupThatWasAlreadyOpen() async throws {
    // A menu left open by a neighbouring slot passes the geometric anchor test — slots sit ~17px
    // apart while the bands are ±96px and ~500px. Only "it appeared after we actuated" separates it
    // from ours, and navigating the wrong one mounts the plug-in on somebody else's slot.
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, leftoverNeighbourMenuVisible: true)
    let obj = await runRealInsert(runtime: fixture.runtime)
    let leftoverID = try #require(fixture.leftoverMenuItemID)
    #expect(!fixture.actions.touched(elementID: leftoverID))
    // and the run still did its real work, so this is not an absence caused by nothing happening
    #expect(try #require(obj["state"] as? String) == "A")
    #expect(fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
}

@Test func testPlugin425FullInsertWritesNoAttributesAnywhereInThePopup() async throws {
    // The unit-level discovery test proves the recursive walk writes nothing. This asserts the same
    // property end-to-end through the real driver, where the pop-up carries a search field: a whole
    // successful insert must not set a single attribute on any pop-up element.
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true)
    let obj = await runRealInsert(runtime: fixture.runtime)
    #expect(try #require(obj["state"] as? String) == "A")
    #expect(!fixture.actions.touched(elementID: fixture.searchFieldID))
    // Selection precedes the popup and uses AXSelectedChildren on the acquired track rail.
    // Keep every write in the recorder: no other target/attribute, and no write after the
    // opener, is permitted. In particular, this must still catch writes to popup elements.
    #expect(!fixture.actions.attributeWrites.isEmpty)
    for write in fixture.actions.attributeWrites {
        #expect(write.elementID == fixture.trackHeadersGroupID)
        #expect(write.attribute == kAXSelectedChildrenAttribute as String)
        #expect(!write.popupWasOpen)
    }
}

@Test func testPlugin425NeverPicksAFormatLabelledEntryThatOwnsItsOwnMenu() async throws {
    // A "Mono" entry that owns a submenu is a category wearing a format name. It satisfies the
    // format-label check, so only the terminal requirement keeps AXPick off it.
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, includeNonTerminalFormatEntry: true)
    let obj = await runRealInsert(runtime: fixture.runtime)
    // Same reasoning: show the flow reached the pick, so "the category was untouched" is a result
    // rather than a consequence of nothing having happened.
    #expect(fixture.actions.contains(elementID: fixture.slotItemID, action: kAXPressAction as String))
    let entryID = try #require(fixture.nonTerminalFormatEntryID)
    #expect(!fixture.actions.touched(elementID: entryID))
    // No terminal format leaf exists here, so nothing may be picked and no insert may be claimed.
    #expect(!fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
    #expect(try #require(obj["state"] as? String) != "A")
}

@Test func testPlugin425NeverActuatesInsideANonFormatSubmenu() async throws {
    // Logic exposes category entries named like plug-ins, so "the matched item owns an AXMenu" does
    // not mean that menu is a channel-format chooser. Entering it and picking whatever sits first
    // would actuate a target nothing identified.
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, includeNonFormatSubmenu: true)
    let obj = await runRealInsert(runtime: fixture.runtime)
    // An absence assertion proves nothing if the flow never got there, so prove it did: the slot was
    // opened and the exact Gain entry — not anything inside the foreign submenu — was picked.
    // The slot really was opened, so the refusals below are results rather than a run that did
    // nothing.
    #expect(fixture.actions.contains(elementID: fixture.slotItemID, action: kAXPressAction as String))
    // Nothing inside the foreign submenu may be actuated...
    for id in fixture.nonFormatSubmenuItemIDs {
        #expect(!fixture.actions.touched(elementID: id))
    }
    // ...and neither may its OWNER. An entry that owns a submenu we cannot identify as channel
    // formats is a category wearing the plug-in's name; picking it actuates a category. The earlier
    // revision of this test asserted that pick as the expected behaviour.
    #expect(!fixture.actions.contains(elementID: fixture.leafItemID, action: kAXPickAction as String))
    // With no terminal target identified, the operation must not claim a verified insert.
    #expect(try #require(obj["state"] as? String) != "A")
}

@Test func testPlugin425SlotThatFillsRightBeforeThePressIsNotPressed() async throws {
    // After the inventory and the first slot check, right before the press.
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true, occupySlotAtBaseline: true)
    let obj = await runRealInsert(runtime: fixture.runtime)

    let state = try #require(obj["state"] as? String)
    #expect(state == "C")
    let stage = try #require(obj["setup_stage"] as? String)
    #expect(stage == "target_slot_no_longer_empty")
    let writeAttempted = try #require(obj["write_attempted"] as? Bool)
    #expect(!writeAttempted)
    #expect(!fixture.actions.touched(elementID: fixture.slotItemID))
    #expect(!fixture.actions.touched(elementID: fixture.leafItemID))
}

/// Records which elements received a `kAXPress` when the default action-
/// recording is bypassed by an injected `performActionHandler` (contract C).
/// Invoked sequentially within one test (awaited), so plain mutation is
/// race-free here; `@unchecked Sendable` documents that.
private final class AXPressRecorder: @unchecked Sendable {
    private(set) var pressedElementIDs: [Int] = []
    func record(_ id: Int) { pressedElementIDs.append(id) }
}

/// #474 — an entry whose enabled state cannot be read must not be pressed.
///
/// `AXEnabled` is the one signal that distinguishes "will act" from "will do nothing" before the
/// press, and the pick path used to treat an unreadable value as enabled. Measured on Logic 12.3 with
/// the plug-in menu chain open, all 1090 items expose a readable value and 264 are disabled —
/// section headers such as "Recent" among them — so this is a population the picker can land on.
@Test func testPlugin474LeafWithUnreadableEnabledStateIsNotPressed() async throws {
    // The gap is an UNREADABLE attribute, not a readable false: a readable false is already refused
    // by the lenient discovery check, so a fixture that sets `enabled: false` tests behaviour that
    // already worked. Build the item without the attribute at all, which is what "unreadable" means.
    let b = FakeAXRuntimeBuilder()
    let unreadable = b.element(9500)
    b.setAttribute(unreadable, kAXRoleAttribute as String, kAXMenuItemRole as String)
    b.setAttribute(unreadable, kAXTitleAttribute as String, "Gain")
    let rootMenu = addMenu(b, 9501, children: [unreadable])
    let recorder = AXPressRecorder()
    let runtime = b.makeAXRuntime(
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            recorder.record(b.elementID(element))
            return true
        }
    )

    let click = await AccessibilityChannel.clickPluginInAnchoredSlotPopup(
        pluginID: "logic.stock.effect.gain",
        displayName: "Gain",
        rootMenu: rootMenu,
        runtime: runtime
    )

    #expect(click == nil)
    #expect(!recorder.pressedElementIDs.contains(b.elementID(unreadable)))
}

/// The same fixture with the entry enabled must succeed, so the test above fails for the reason it
/// names rather than because nothing could ever be picked.
@Test func testPlugin474EnabledLeafIsStillPressed() async throws {
    let b = FakeAXRuntimeBuilder()
    let target = addMenuItem(b, 9510, title: "Gain")
    let rootMenu = addMenu(b, 9511, children: [target])
    let recorder = AXPressRecorder()
    let runtime = b.makeAXRuntime(
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            recorder.record(b.elementID(element))
            return true
        }
    )

    let click = await AccessibilityChannel.clickPluginInAnchoredSlotPopup(
        pluginID: "logic.stock.effect.gain",
        displayName: "Gain",
        rootMenu: rootMenu,
        runtime: runtime
    )

    #expect(click != nil)
    #expect(recorder.pressedElementIDs.contains(b.elementID(target)))
}

/// #475 — an unreadable mixer child renumbers every later strip, so ordinal addressing stops meaning
/// what the caller asked for.
///
/// `mixerChannelStrips` filters to layout items; a child whose role cannot be read is dropped and
/// each later strip moves down one. Callers address strips by ordinal, so a request for track 0 would
/// act on physical strip 1. No downstream readback can catch it — the readback reads the same shifted
/// list — so the write path refuses rather than addressing a list it cannot trust.
@Test func testPlugin475UnreadableMixerChildIsNotSilentlyRenumbered() async throws {
    let b = FakeAXRuntimeBuilder()
    let mixer = b.element(9600)
    let ghost = b.element(9601)      // role unreadable: dropped by the filter
    let stripA = b.element(9602)
    let stripB = b.element(9603)
    b.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    // `ghost` deliberately has NO role attribute.
    b.setAttribute(stripA, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setAttribute(stripB, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setChildren(mixer, [ghost, stripA, stripB])

    let runtime = b.makeAXRuntime(setAttributeHandler: nil, performActionHandler: { _, _ in false })
    let enumeration = try #require(AXLogicProElements.stripEnumeration(in: mixer, runtime: runtime))

    // The filter still yields two strips, but they are NOT at the ordinals the caller means: the
    // caller's "strip 0" is physically the second child here.
    #expect(enumeration.strips.count == 2)
    #expect(enumeration.unreadableChildren == 1)
}

@Test func testPlugin475FullyReadableMixerReportsNoUnreadableChildren() async throws {
    let b = FakeAXRuntimeBuilder()
    let mixer = b.element(9610)
    let stripA = b.element(9611)
    let stripB = b.element(9612)
    b.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    b.setAttribute(stripA, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setAttribute(stripB, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setChildren(mixer, [stripA, stripB])

    let runtime = b.makeAXRuntime(setAttributeHandler: nil, performActionHandler: { _, _ in false })
    let enumeration = try #require(AXLogicProElements.stripEnumeration(in: mixer, runtime: runtime))

    // The positive twin: a healthy mixer must not be refused, or the guard would block every write.
    #expect(enumeration.strips.count == 2)
    #expect(enumeration.unreadableChildren == 0)
}

private final class AXPressLogBox: @unchecked Sendable {
    private(set) var count = 0
    func bump() { count += 1 }
}

/// #475 — a rollback must undo OUR insert, never whatever is on top of the user's undo stack.
///
/// The rollback matched only the localized "Undo" prefix and pressed the entry it found. Measured on
/// Logic 12.3 the Edit menu offers "Undo Insert Plug-in in Channel Strip" for our own write, and
/// entries such as "Undo selected Channel Strips" for actions that are not ours. Pressing the latter
/// reverts the user's work while reporting a successful rollback.
@Test func testPlugin475RollbackDoesNotUndoSomethingThatIsNotOurInsert() async throws {
    let clicks = AXPressLogBox()
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0,
        strayPluginID: "logic.stock.effect.gain",
        straySlot: 0,
        strayName: "Gain",
        runtime: emptyLogicRuntimeForRollbackTests(),
        undo: { _ in clicks.bump(); return .refused("not_ours") }
    )

    // The properties that protect the user's work: the entry was looked at once, nothing was
    // pressed, and there was no retry — a retry would keep hammering Undo at their stack.
    //
    // `succeeded` is not asserted here. This fixture's strip is empty, so the stray reads as already
    // gone and removal confirms on its own; that says nothing about the refusal.
    #expect(clicks.count == 1)
    #expect(!result.attempted)
    #expect(result.undo == .refused("not_ours"))
}

/// The positive twin: when the entry IS ours, the rollback proceeds, so the refusal above is a
/// decision rather than a path that can never roll anything back.
@Test func testPlugin475RollbackStillProceedsWhenTheEntryIsOurs() async throws {
    let clicks = AXPressLogBox()
    let result = await AccessibilityChannel.verifiedUndoPluginInsert(
        track: 0,
        strayPluginID: "logic.stock.effect.gain",
        straySlot: 0,
        strayName: "Gain",
        runtime: emptyLogicRuntimeForRollbackTests(),
        undo: { _ in clicks.bump(); return .pressed }
    )

    #expect(clicks.count >= 1)
    #expect(result.attempted)
}

/// A strip whose inventory reads empty is the removal-confirmation the rollback polls for.
private func emptyLogicRuntimeForRollbackTests() -> AXLogicProElements.Runtime {
    let b = FakeAXRuntimeBuilder()
    let app = b.element(9700)
    let window = b.element(9701)
    let mixer = b.element(9702)
    let strip = b.element(9703)
    b.setAttribute(app, kAXMainWindowAttribute as String, window)
    b.setChildren(window, [mixer])
    b.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    b.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
    b.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setChildren(mixer, [strip])
    b.setChildren(strip, [addEmptySlot(b, 9704)])
    addPluginTrackAssociation(b, window: window, strip: strip)
    return b.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { _, _ in false })
}

/// #475 — State A must not be granted to a document we can no longer name.
///
/// The front document is checked once, before the work begins. Track select, mixer raise, inventory,
/// pop-up, discovery, pick and poll all happen after it. Switching project inside that window puts
/// both the write and its readback in a different document than the caller named — and every check
/// in between still agrees with itself, because they all read the new document.
@Test func testPlugin475ProjectSwitchedMidInsertIsNotCertified() async throws {
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true)
    let reads = AXPressLogBox()
    let result = await AccessibilityChannel.defaultInsertVerified(
        params: [
            "track": "0", "insert": "0", "plugin": "Gain",
            "mode": "duplicate_applyback", "project_expected_path": coordFreeExpectedPath,
        ],
        runtime: fixture.runtime,
        frontDocumentPath: {
            // The gate's read matches; the post-write re-read finds a different document.
            reads.bump()
            return reads.count == 1 ? coordFreeExpectedPath : "/Users/me/Music/Something Else.logicx"
        }
    )
    let obj = try! JSONSerialization.jsonObject(with: result.message.data(using: .utf8)!) as! [String: Any]

    #expect(try #require(obj["state"] as? String) == "C")
    #expect(try #require(obj["error"] as? String) == "project_identity_mismatch")
    // The write did happen — denying that would be the other kind of dishonesty.
    #expect(try #require(obj["write_attempted"] as? Bool))
    #expect(reads.count >= 2)
}

/// The positive twin: an unchanged document still certifies, so the check above is a decision rather
/// than a path that can never reach State A.
@Test func testPlugin475UnchangedProjectStillCertifies() async throws {
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true)
    let obj = await runRealInsert(runtime: fixture.runtime)
    #expect(try #require(obj["state"] as? String) == "A")
}

// R1116-001: exercise the public exact-slot gates and retained inventory, not
// the live driver (which still has native activation/selection before its seams).
@Test(arguments: [false, true])
func testPlugin1116ExactSlotPreflightNeverTargetsUnpaddedDecoy(_ decoyFirst: Bool) async throws {
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true)
    let b = fixture.builder
    let header = b.element(9003)
    let paddedStrip = b.element(9005)
    b.setAttribute(header, kAXDescriptionAttribute as String, "1개의 ‘ Bass ’ 트랙")
    b.setAttribute(b.element(9050), kAXValueAttribute as String, " Bass ")
    let decoyStrip = b.element(9070)
    let decoyName = b.element(9071)
    let decoySlot = addEmptySlot(b, 9072)
    b.setAttribute(decoyStrip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    b.setAttribute(decoyName, kAXRoleAttribute as String, kAXTextFieldRole as String)
    b.setAttribute(decoyName, kAXDescriptionAttribute as String, "이름")
    b.setAttribute(decoyName, kAXValueAttribute as String, "Bass")
    let paddedMarker = addOccupiedSlot(b, 9073, name: "Gain")
    let decoyMarker = addOccupiedSlot(b, 9074, name: "Compressor")
    b.setChildren(paddedStrip, [b.element(9050)] + framedRows(b, [b.element(9006), paddedMarker]))
    b.setChildren(decoyStrip, [decoyName] + framedRows(b, [decoySlot, decoyMarker]))
    b.setChildren(b.element(9004), decoyFirst ? [decoyStrip, paddedStrip] : [paddedStrip, decoyStrip])
    let fake = FakeInsertDriver(outcome: .transientSetupFailure(stage: "bounded_1116_pre_actuation"))
    let result = await AccessibilityChannel.defaultInsertVerified(
        params: insertParams(), runtime: fixture.runtime, frontDocumentPath: { expectedPath },
        insertDriver: { track, insert, pluginID, query, runtime in
            // This reader executes inside the public operation's retained
            // binding TaskLocal. Distinct real fixture inventories identify the
            // authorized strip independently, before any insertion action.
            let inventory = AccessibilityChannel.fullStripInventory(track: track, runtime: runtime)
            #expect(inventory?[1]?.name == "Gain", "Compressor belongs only to the unpadded decoy")
            #expect(inventory?[0] == nil, "the requested physical slot remains empty")
            return await fake.driver(track, insert, pluginID, query, runtime)
        }, rollback: fakeRollback()
    )
    let object = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    #expect(object["state"] as? String == "C")
    let attempted = try #require(object["write_attempted"] as? Bool)
    #expect(!attempted)
    if fake.invoked {
        #expect(fake.lastTrack == 0 && fake.lastInsert == 0)
        #expect(object["setup_stage"] as? String == "bounded_1116_pre_actuation")
    } else {
        #expect(object["error"] as? String == "incomplete_inventory", "a safe binding refusal is also permitted")
    }
    #expect(fixture.actions.calls.isEmpty && fixture.actions.attributeWrites.isEmpty)
    let paddedSlots = try #require(AXLogicProElements.audioPluginInsertSlots(in: paddedStrip, runtime: fixture.runtime.ax))
    let decoySlots = try #require(AXLogicProElements.audioPluginInsertSlots(in: decoyStrip, runtime: fixture.runtime.ax))
    #expect(paddedSlots.count == 2 && paddedSlots[0].isEmpty && paddedSlots[1].name == "Gain")
    #expect(decoySlots.count == 2 && decoySlots[0].isEmpty && decoySlots[1].name == "Compressor")
}

@Test func testPlugin1116SinglePaddedReferenceInsertAllowsExistingDriver() async throws {
    let fixture = makeSlotPopupInsertFixture(mountGainOnLeafPick: true)
    let b = fixture.builder
    b.setAttribute(b.element(9003), kAXDescriptionAttribute as String, "1개의 ‘ Bass ’ 트랙")
    b.setAttribute(b.element(9050), kAXValueAttribute as String, " Bass ")
    let fake = FakeInsertDriver(outcome: .mounted(slot: 0, pluginID: "logic.stock.effect.gain", observedName: "Gain"))
    let result = await AccessibilityChannel.defaultInsertVerified(
        params: ["track": "0", "insert": "0", "plugin": "Gain", "mode": "duplicate_applyback",
                 "project_expected_path": expectedPath, "expected_track_name": " Bass ",
                 "expected_slot_read_status": "empty", "expected_plugin_identity": ""],
        runtime: fixture.runtime, frontDocumentPath: { expectedPath },
        insertDriver: fake.driver, rollback: fakeRollback()
    )
    let object = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    #expect(object["state"] as? String == "A")
    #expect(fake.invoked)
    #expect(fake.lastTrack == 0 && fake.lastInsert == 0)
    #expect(fixture.actions.calls.isEmpty && fixture.actions.attributeWrites.isEmpty)
    let slots = try #require(AXLogicProElements.audioPluginInsertSlots(in: b.element(9005), runtime: fixture.runtime.ax))
    #expect(slots.count == 1 && slots[0].isEmpty, "this positive covers authorization, not a simulated or native mount")
}
