import ApplicationServices
import Foundation

/// plugin.remove (#1618): empties one occupied Audio FX slot through that slot's own plug-in menu,
/// the inverse of `insert_plugin`. The slot is named by track, slot and the plug-in the caller
/// expects there; the whole chain is read back afterwards.
extension AccessibilityChannel {
    /// How the strip changed between the census before the press and the read after it.
    enum RemoveChainOutcome: Equatable {
        /// Exactly the target row changed, and it reads empty now.
        case removed
        /// Nothing changed.
        case unchanged
        /// Any other change: another row, or the target holding something else.
        case unexpectedChange
        /// A snapshot is missing or holds a row that did not read.
        case unreadable
    }

    static func classifyRemoveChain(
        before: [InsertSlotSnapshot], after: [InsertSlotSnapshot]?, slot: Int
    ) -> RemoveChainOutcome {
        guard let after, before.allSatisfy(\.proves), after.allSatisfy(\.proves) else { return .unreadable }
        // A row that does not read back is unknown, not empty: every occupied row of the baseline
        // and the target itself must be present in the after-read (review 1618-CHAIN).
        let lastNeeded = max(slot, before.lastIndex(where: { $0.status != .empty }) ?? slot)
        guard lastNeeded < after.count else { return .unreadable }
        let empty = InsertSlotSnapshot(status: .empty, name: nil)
        func row(_ chain: [InsertSlotSnapshot], _ index: Int) -> InsertSlotSnapshot {
            index < chain.count ? chain[index] : empty
        }
        let changed = (0..<max(before.count, after.count, slot + 1)).filter { row(before, $0) != row(after, $0) }
        if changed.isEmpty { return .unchanged }
        return changed == [slot] && row(after, slot).status == .empty ? .removed : .unexpectedChange
    }

    /// Whether a slot reading `observed` holds the plug-in the caller named: the exact slot name,
    /// or a stock effect whose measured slot names include it (`Pitch Correction` reads `PitchCor`).
    static func removeTargetMatches(expected: String, observed: String) -> Bool {
        let trimmed = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed == observed.trimmingCharacters(in: .whitespacesAndNewlines) { return true }
        return pluginInsertSpec(named: trimmed)?.matches(observed) ?? false
    }

    /// The button of an occupied slot that opens its plug-in menu, told apart by its action names.
    static func pluginSlotMenuButton(in slot: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
        let menuButtons = AXHelpers.getChildren(slot, runtime: runtime).filter { child in
            guard (AXHelpers.getRole(child, runtime: runtime) ?? "") == (kAXButtonRole as String),
                  case let .success(actions) = AXHelpers.getActionNamesResult(child, runtime: runtime) else {
                return false
            }
            return pluginSlotControlOpensMenu(actionNames: actions)
        }
        return menuButtons.count == 1 ? menuButtons[0] : nil
    }

    /// The one `No Plug-in` item of the open plug-in menu, or nil.
    static func noPluginMenuItem(in menu: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
        let items = AXHelpers.getChildren(menu, runtime: runtime).filter {
            (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXMenuItemRole as String)
                && AXHelpers.getTitle($0, runtime: runtime).map {
                    AXLocalePolicy.pluginSlotNoPluginMenuItem.matches($0)
                } == true
        }
        return items.count == 1 ? items[0] : nil
    }

    static func defaultRemovePlugin(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        openMenu: (AXUIElement, AXHelpers.Runtime) -> Bool = openPluginSlotMenu,
        pressNoPlugin: (AXUIElement, AXHelpers.Runtime) async -> Bool? = pressLiveNoPluginItem,
        readbackTimeoutMs: Int = 2_000
    ) async -> ChannelResult {
        let track = params["track"].flatMap(Int.init)
        guard AXMixerStripBinding.current != nil || (track ?? -1) >= 0,
              let slotIndex = params["slot"].flatMap(Int.init), slotIndex >= 0,
              let expected = params["plugin_name"], !expected.isEmpty else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "remove_plugin requires 'track' (Int >= 0) or a 'target_ref', 'slot' (Int >= 0) and the plug-in expected there as 'plugin_name'"
            ))
        }
        var base: [String: Any] = ["track": track ?? NSNull(), "slot": slotIndex, "plugin_name": expected]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ extras: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(
                error: error, hint: "refusing remove_plugin: " + hint,
                extras: base.merging(extras) { $1 }.merging(["write_attempted": false]) { $1 }
            ))
        }
        // The strip list must read whole (#290/#982).
        guard AXLogicProElements.appRoot(runtime: runtime) != nil,
              let mixer = AXLogicProElements.mixerAreaLookup(runtime: runtime).mixer,
              let enumeration = AXLogicProElements.stripEnumeration(in: mixer, runtime: runtime.ax),
              enumeration.unreadableChildren == 0 else {
            return refuse(.elementNotFound, "the visible Mixer's strips did not all read, so no strip can be addressed")
        }
        var unproved = ""
        guard let (position, strip) = AXPluginTrackBinding.requestedStrip(
            track: track ?? -1, mixer: mixer, runtime: runtime, onRefusal: { unproved = $0 }) else {
            return refuse(.elementNotFound, AXPluginTrackBinding.unprovedStripHint,
                          ["strip_unproved_reason": unproved, "visible_strips": enumeration.strips.count])
        }
        base["mixer_strip_index"] = position
        guard let slots = AXLogicProElements.audioPluginInsertSlots(in: strip, runtime: runtime.ax),
              !slots.contains(where: { $0.readStatus == .unclassified }) else {
            return refuse(.elementNotFound, "the strip's insert slots did not read or could not be classified")
        }
        let baseline = slots.map(InsertSlotSnapshot.init)
        guard baseline.allSatisfy(\.proves) else {
            return refuse(.elementNotFound, "a plug-in on this strip did not read, so the chain after the "
                + "removal could not be shown unchanged")
        }
        base["slots_before"] = slots.map { $0.name.map { $0 as Any } ?? NSNull() }
        guard slotIndex < slots.count else {
            return refuse(.elementNotFound, "plugin slot out of range for visible mixer strip",
                          ["visible_slots": slots.count])
        }
        let target = slots[slotIndex]
        guard target.readStatus == .occupiedReadable, let observedName = target.name else {
            return refuse(.elementNotFound, target.isEmpty
                ? "slot_empty: there is no plug-in in this slot to remove"
                : "the plug-in in this slot did not read, so it cannot be shown to be the one named")
        }
        guard removeTargetMatches(expected: expected, observed: observedName) else {
            return refuse(.staleSnapshot, "slot holds '\(observedName)', not '\(expected)'",
                          ["observed_plugin_name": observedName])
        }
        guard let menuButton = pluginSlotMenuButton(in: target.element, runtime: runtime.ax) else {
            return refuse(.elementNotFound, "the slot has no single control that opens its plug-in menu")
        }
        // A plug-in menu already open belongs to some other control; pressing its No Plug-in would
        // empty a slot this call never named (review 1618-MENU).
        if let app = AXLogicProElements.appRoot(runtime: runtime),
           findAudioPluginRootMenu(in: app, runtime: runtime.ax) != nil {
            return refuse(.unsupportedState, "a plug-in menu is already open, so the menu this call "
                + "opens could not be told apart from it")
        }
        let population = PluginDrawing.read(mixer, runtime: runtime)
        let stripName = AXPluginInstanceIdentity.nameForComparison(strip, runtime: runtime.ax)
        let stripNames = enumeration.strips.map { AXPluginInstanceIdentity.nameForComparison($0, runtime: runtime.ax) }
        // Measured live (Logic 13.0, ko): AXShowMenu on this control reports failure while the menu
        // it opened stays on screen, so its return value cannot say whether a menu is open. The
        // menu itself is looked for, and anything left open is cleaned up on refusal.
        let menuActionReported = openMenu(menuButton, runtime.ax)
        guard let picked = await pressNoPlugin(AXLogicProElements.appRoot(runtime: runtime) ?? mixer, runtime.ax) else {
            return refuse(OperationTraceContext.menuChoiceError, "Stopped before picking No Plug-in.")
        }
        guard picked else {
            let cleanup = livePluginPopupMenuCleaner(runtime)
            var extras = pluginPopupMenuStateFields(cleanup)
            extras["menu_failure"] = "no_plugin_item_not_found"
            extras["menu_open_action_reported"] = menuActionReported
            return refuse(.elementNotFound,
                          "the slot's plug-in menu offered no single 'No Plug-in' item; nothing was pressed in it",
                          extras)
        }

        // Independent readback: the chain is read again, row by row, until the target reads empty.
        var after: [InsertSlotSnapshot]?
        var outcome = RemoveChainOutcome.unreadable
        let deadline = Date().addingTimeInterval(Double(readbackTimeoutMs) / 1000.0)
        repeat {
            after = pluginSlotSnapshot(position: position, runtime: runtime)
            if after?.count == slotIndex, slotIndex > 0, emptiedRowIsClipped(position: position, runtime: runtime) {
                after?.append(.init(status: .empty, name: nil))
            }
            outcome = classifyRemoveChain(before: baseline, after: after, slot: slotIndex)
            if outcome == .removed { break }
            try? await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        // The readback is by ordinal; it speaks for the target only while the Mixer strip list reads
        // as it did at the press (review 1618-TARGET).
        func removalIsBound() -> Bool {
            guard let live = AXLogicProElements.getMixerArea(runtime: runtime), CFEqual(live, mixer),
                  stripStillTheTarget(position: position, name: stripName, names: stripNames, runtime: runtime)
            else { return false }
            guard let population else {
                return AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?
                    .strips.elementsEqual(enumeration.strips, by: { CFEqual($0, $1) }) == true
            }
            guard population.drawing.elements.elementsEqual(enumeration.strips, by: { CFEqual($0, $1) }),
                  population.chains[position][slotIndex]?.name == observedName,
                  let next = population.after(position: position, slot: slotIndex, removing: true, runtime: runtime),
                  let rows = verifiedInsertSlots(in: next.drawing.elements[position], runtime: runtime.ax)
            else { return false }
            let chain = rows.map(InsertSlotSnapshot.init)
            return chain == after || chain + [.init(status: .empty, name: nil)] == after
        }
        if outcome == .removed, !removalIsBound() {
            outcome = .unreadable
            base["chain_change_reason"] = "target_not_stable"
        }
        var extras = base
        extras["write_attempted"] = true
        extras["removed_plugin_name"] = observedName
        extras["verify_source"] = "ax_plugin_slot"
        extras["slots_after"] = after.map { $0.map { $0.name.map { $0 as Any } ?? NSNull() } } ?? NSNull()
        extras["preexisting_slots_unchanged"] = outcome == .removed
        // The press did nothing that shows: its menu may still be open.
        if outcome == .unchanged {
            extras.merge(pluginPopupMenuStateFields(livePluginPopupMenuCleaner(runtime))) { _, new in new }
        }
        if outcome != .removed { extras["safe_to_retry"] = false }
        switch outcome {
        case .removed:
            // The inverse is insert_plugin of the same stock effect into the same slot. A plug-in
            // insert_plugin cannot name (not in the measured canon) has none.
            if let track, let spec = pluginInsertSpec(named: expected) ?? pluginInsertSpec(named: observedName) {
                extras["inverse"] = [
                    "tool": "logic_mixer", "command": "insert_plugin",
                    "params": ["track": track, "slot": slotIndex, "plugin_name": spec.canonicalName,
                               "confirmed": true] as [String: Any],
                    // A slot read shows the plug-in's name only: its channel configuration, settings
                    // and bypass are not recovered, so replaying this restores identity and slot
                    // alone (review 1618-RESTORE). A strip offering several configurations may
                    // refuse it until `configuration` is added.
                    "restores": ["plugin_identity", "slot"],
                    "not_restored": ["channel_configuration", "settings", "bypass"],
                ] as [String: Any]
            } else {
                extras["inverse"] = NSNull()
                extras["inverse_unavailable_reason"] = track == nil ? "strip_reference_ends_with_this_change" : "plugin_not_in_insert_canon"
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        case .unchanged:
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        case .unexpectedChange:
            extras["chain_change_reason"] = "unexpected_chain_change"
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        case .unreadable:
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
    }

    /// When the plug-ins left on the strip take every full row, the row of the one that was removed is the clipped row below
    /// them, which the census does not list (13.0.1, 12-29: the last of four). Its shape proves the row empty; a row that
    /// merely did not read has no such stub.
    private static func emptiedRowIsClipped(position: Int, runtime: AXLogicProElements.Runtime) -> Bool {
        guard let host = trailingRowHost(runtime), host != .older,
              let mixer = AXLogicProElements.getMixerArea(runtime: runtime),
              let strips = AXLogicProElements.mixerChannelStrips(in: mixer, runtime: runtime.ax), strips.indices.contains(position),
              let slots = verifiedInsertSlots(in: strips[position], runtime: runtime.ax),
              let children = AXLogicProElements.childrenIfRead(strips[position], runtime: runtime.ax) else { return false }
        return AXLogicProElements.trailingAppendStub(after: slots, children: children, runtime: runtime.ax) != nil
    }

    static func openPluginSlotMenu(_ button: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        if case let .success(actions) = AXHelpers.getActionNamesResult(button, runtime: runtime),
           actions.contains(kAXShowMenuAction as String) {
            return AXHelpers.performAction(button, kAXShowMenuAction, runtime: runtime)
        }
        return AXHelpers.performAction(button, kAXPressAction, runtime: runtime)
    }

    /// Waits for the plug-in menu and presses its one `No Plug-in` item. False: there was no such item.
    /// AX can answer an error to a press Logic carried out, so its answer is not passed on.
    /// nil means the choice was stopped. Never run a global cleaner in that case.
    static func pressLiveNoPluginItem(_ app: AXUIElement, runtime: AXHelpers.Runtime) async -> Bool? {
        var acquired: AXUIElement?
        let item = await pollMenu {
            acquired = findAudioPluginRootMenu(in: app, runtime: runtime)
            return acquired.flatMap { noPluginMenuItem(in: $0, runtime: runtime) }
        }
        guard item == nil ? OperationTraceContext.canPrepareMenu : OperationTraceContext.admitMenuChoice() else {
            if let acquired, let current = findAudioPluginRootMenu(in: app, runtime: runtime),
               CFEqual(acquired, current) {
                _ = AXHelpers.performAction(acquired, kAXCancelAction, runtime: runtime)
            }
            return nil
        }
        guard let item else { return false }
        _ = AXHelpers.performAction(item, kAXPressAction, runtime: runtime)
        return true
    }
}
