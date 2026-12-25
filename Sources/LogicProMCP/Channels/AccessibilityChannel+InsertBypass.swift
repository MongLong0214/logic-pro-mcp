@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// One read of the bound Mixer strip for `plugins.set_bypass_verified` (#1694).
    ///
    /// The target is the insert slot at a physical position, held as its AX element. Nothing here
    /// keys on the plug-in's name: two copies of one plug-in on a strip are two elements (#726).
    /// A reading exists only when every part of the strip read; anything unread makes it nil, so an
    /// unknown is never compared as equal to another unknown.
    struct InsertBypassReading {
        struct Slot: Equatable {
            let index: Int
            let status: String
            let name: String?
            let bypassed: Bool?
        }
        let slotElements: [AXUIElement]
        let slots: [Slot]
        /// The target slot's own bypass toggle and its value.
        let control: AXUIElement?
        let value: Bool?
        let sends: [SendSlotObservation]
        /// Every non-insert strip child and its descendants (depth 4): depth, role, description,
        /// title and typed value. Numbers stay numbers, so a fader at 100 and at 90 differ.
        let otherControls: [String]
        let output: AXLogicProElements.OutputSlotReading
    }

    /// Assigned send groups seen by the send census during one read.
    final class SendGroups { var elements: [AXUIElement] = [] }

    /// A typed, status-preserving rendering of one AX attribute; nil when it could not be read.
    private static func typedAttribute(_ element: AXUIElement, _ attribute: String, runtime: AXHelpers.Runtime) -> String? {
        let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(element, attribute, runtime: runtime)
        switch read {
        case .failure(let error): return error.isDefinitiveAbsence ? "-" : nil
        case .success(nil): return "-"
        case .success(let value?):
            if CFGetTypeID(value) == CFStringGetTypeID(), let text = value as? String { return "s:" + text }
            if CFGetTypeID(value) == CFBooleanGetTypeID(), let flag = value as? Bool { return "b:\(flag)" }
            if CFGetTypeID(value) == CFNumberGetTypeID(), let number = value as? NSNumber { return "n:" + number.stringValue }
            if CFGetTypeID(value) == AXUIElementGetTypeID() { return "e" }
            return "o:" + String(describing: value)
        }
    }

    /// One classification of every strip child: an Audio FX insert, a positively identified
    /// non-insert (an assigned send group, or a slot-shaped row the shared enumerator set aside as
    /// the instrument slot), or anything else. True when "anything else" still carries an insert
    /// row's open or bypass control in its description or title: it could be an insert whose row is
    /// partly hidden, and slots after it would be renumbered onto it. A list menu alone is not an
    /// insert row: the automation-mode group carries one and nothing else.
    static func hasUnresolvedInsertRow(
        children: [AXUIElement], inserts: [AXLogicProElements.PluginInsertSlot],
        sendGroups: [AXUIElement], runtime: AXHelpers.Runtime
    ) -> Bool {
        unresolvedInsertRow(children: children, inserts: inserts, sendGroups: sendGroups, runtime: runtime) != nil
    }

    /// The first strip child `hasUnresolvedInsertRow` objects to, by its position among the strip's
    /// children, with the insert-row labels its children carry.
    static func unresolvedInsertRow(
        children: [AXUIElement], inserts: [AXLogicProElements.PluginInsertSlot],
        sendGroups: [AXUIElement], runtime: AXHelpers.Runtime
    ) -> (offset: Int, element: AXUIElement, labels: [String])? {
        func insertRowLabels(_ element: AXUIElement) -> [String] {
            [AXHelpers.getDescription(element, runtime: runtime), AXHelpers.getTitle(element, runtime: runtime)]
                .compactMap { $0 }.filter { label in
                    AXLocalePolicy.pluginSlotOpenControl.matches(label) || AXLocalePolicy.pluginSlotListControl.matches(label)
                        || AXLocalePolicy.pluginBypassControl.matches(label)
                }
        }
        for (offset, child) in children.enumerated()
        where !inserts.contains(where: { CFEqual($0.element, child) })
            && !sendGroups.contains(where: { CFEqual($0, child) })
            && !AXLogicProElements.isOccupiedPluginSlotElement(child, runtime: runtime) {
            let labels = AXHelpers.getChildren(child, runtime: runtime).flatMap(insertRowLabels)
            // An insert row always carries its own editor (open) control or bypass toggle; a list
            // menu alone is not one (Logic's automation-mode group carries only that menu).
            let carriesSlotControl = labels.contains { label in
                AXLocalePolicy.pluginSlotOpenControl.matches(label) || AXLocalePolicy.pluginBypassControl.matches(label)
            }
            if carriesSlotControl { return (offset, child, labels) }
        }
        return nil
    }

    /// Why one strip read gave no reading: the check that failed, by name, and what it observed.
    /// Reported as `read_failure` in the refusal, so a refusal says which part of the strip did not
    /// read instead of listing every part that might not have.
    struct InsertBypassReadFailure {
        let check: String
        var observed: [String: Any] = [:]

        var payload: [String: Any] { observed.merging(["check": check]) { _, check in check } }
    }

    enum InsertBypassRead {
        case reading(InsertBypassReading)
        case failed(InsertBypassReadFailure)

        var reading: InsertBypassReading? {
            if case .reading(let reading) = self { return reading }
            return nil
        }
    }

    /// Reads the strip in `AXMixerStripBinding.current`. Nil when the binding is no longer the live
    /// strip of its Mixer, or when any slot, send, I/O or other control did not read.
    static func readInsertBypass(slot: Int, runtime: AXLogicProElements.Runtime) -> InsertBypassReading? {
        readInsertBypassChecked(slot: slot, runtime: runtime).reading
    }

    /// `readInsertBypass` with the reason when there is no reading: every guard names itself.
    static func readInsertBypassChecked(slot: Int, runtime: AXLogicProElements.Runtime) -> InsertBypassRead {
        func failed(_ check: String, _ observed: [String: Any] = [:]) -> InsertBypassRead {
            .failed(.init(check: check, observed: observed))
        }
        let sendGroups = SendGroups()
        guard let physical = AXMixerStripBinding.current else { return failed("strip_binding_absent") }
        if case .refused(let check, let observed) = physical.liveIndex(runtime: runtime) {
            return failed("strip_not_live", observed.merging(["live_index_check": check]) { _, new in new })
        }
        guard let children = AXLogicProElements.childrenIfRead(physical.strip, runtime: runtime.ax) else {
            return failed("strip_children_unread")
        }
        guard let sends = AXLogicProElements.sendSlotObservations(in: physical.strip, runtime: runtime.ax,
            observingAssignedGroup: { sendGroups.elements.append($0.group) }) else { return failed("send_slots_unread") }
        let output = AXLogicProElements.outputSlotReading(in: physical.strip, runtime: runtime.ax)
        guard output != .unreadable else { return failed("output_slot_unreadable") }
        let inserts = AXLogicProElements.audioPluginInsertSlots(children: children, runtime: runtime.ax)
        // Every occupied slot needs its name, so slots are compared on evidence. A peer whose bypass
        // did not read stays nil here: the verified no-op needs only the target, and a write refuses it.
        let unreadSlots = inserts.filter { $0.readStatus == .unclassified || $0.readStatus == .occupiedUnreadable }
        guard unreadSlots.isEmpty else {
            return failed(unreadSlots.contains { $0.readStatus == .unclassified } ? "insert_slots_unclassified" : "insert_slot_name_unread",
                          ["slots": inserts.map { slot -> [String: Any] in
                              ["index": slot.index, "read_status": slot.readStatus.rawValue, "name": slot.name.map { $0 as Any } ?? NSNull()] }])
        }
        if let row = unresolvedInsertRow(children: children, inserts: inserts, sendGroups: sendGroups.elements, runtime: runtime.ax) {
            return failed("unresolved_insert_row", [
                "child_index": row.offset, "role": AXHelpers.getRole(row.element, runtime: runtime.ax) ?? NSNull(),
                "description": AXHelpers.getDescription(row.element, runtime: runtime.ax) ?? NSNull(),
                "insert_row_labels": row.labels,
            ])
        }
        var others: [String] = []
        for (offset, child) in children.enumerated() where !inserts.contains(where: { CFEqual($0.element, child) }) {
            // A child that is not a slot must read completely. One whose children did not read, or a
            // group with none, could be an insert row the enumerator skipped; slots after it would be
            // renumbered, so the whole reading is refused.
            let role = typedAttribute(child, kAXRoleAttribute as String, runtime: runtime.ax)
            let site: [String: Any] = ["child_index": offset, "role": role ?? NSNull(),
                                         "description": AXHelpers.getDescription(child, runtime: runtime.ax) ?? NSNull()]
            guard let walk = AXLogicProElements.preOrderDescendants(of: child, maxDepth: 4, runtime: runtime.ax) else {
                return failed("strip_control_children_unread", site)
            }
            if role == "s:" + (kAXGroupRole as String), walk.isEmpty { return failed("empty_group_on_strip", site) }
            for (element, depth) in [(child, 0)] + walk.map({ ($0.element, $0.depth) }) {
                var row = ["\(depth)"]
                for attribute in [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] as [String] {
                    guard let value = typedAttribute(element, attribute, runtime: runtime.ax) else {
                        return failed("strip_control_attribute_unread", site.merging(
                            ["depth": depth, "attribute": attribute, "row_so_far": row.joined(separator: "|")]) { _, new in new })
                    }
                    row.append(value)
                }
                others.append(row.joined(separator: "|"))
            }
        }
        let target = inserts.first(where: { $0.index == slot && $0.occupied })
        let control = target.flatMap { AXLogicProElements.pluginSlotBypassControl($0.element, runtime: runtime.ax) }
        return .reading(InsertBypassReading(
            slotElements: inserts.map(\.element),
            slots: inserts.map { .init(index: $0.index, status: $0.readStatus.rawValue, name: $0.name, bypassed: $0.isBypassed) },
            control: control,
            value: control.flatMap { AXValueExtractors.extractButtonState($0, runtime: runtime.ax) },
            sends: sends, otherControls: others, output: output))
    }

    /// The strip's "EQ" thumbnail button mirrors its Channel EQ insert: bypassing that insert flips
    /// the button's value (measured live, ko Logic 13: 켬 -> 끔, #1906 P2 LB-40). That one row may
    /// change its value, only when the target is Channel EQ; any other difference still refuses.
    static func channelEQButtonFollowsTarget(_ before: InsertBypassReading, _ after: InsertBypassReading, slot: Int) -> Bool {
        guard before.slots.first(where: { $0.index == slot })?.name == "Channel EQ",
              before.otherControls.count == after.otherControls.count else { return false }
        let changed = zip(before.otherControls, after.otherControls).filter { $0 != $1 }
        guard changed.count == 1, let (b, a) = changed.first else { return false }
        let bf = b.split(separator: "|", omittingEmptySubsequences: false)
        let af = a.split(separator: "|", omittingEmptySubsequences: false)
        return bf.count == 5 && af.count == 5 && bf[1] == "s:AXButton" && bf[2].hasPrefix("s:")
            && AXLocalePolicy.mixerEQButton.matches(String(bf[2].dropFirst(2)), mode: .exactStrict) && bf.dropLast() == af.dropLast()
    }

    /// True when `after` is the same strip as `before` with every slot held by the same element,
    /// and nothing but the target slot's bypass differs.
    static func insertBypassOnlyTargetChanged(_ before: InsertBypassReading, _ after: InsertBypassReading, slot: Int) -> Bool {
        guard before.slotElements.count == after.slotElements.count,
              zip(before.slotElements, after.slotElements).allSatisfy({ CFEqual($0, $1) }),
              let beforeControl = before.control, let afterControl = after.control, CFEqual(beforeControl, afterControl),
              before.sends == after.sends,
              before.otherControls == after.otherControls || channelEQButtonFollowsTarget(before, after, slot: slot),
              before.output == after.output, before.output != .unreadable else { return false }
        // Peer bypass must be read on both sides; nil is unproven, never equal.
        guard (before.slots + after.slots).allSatisfy({ $0.index == slot || $0.status == "empty" || $0.bypassed != nil }) else {
            return false
        }
        func masked(_ slots: [InsertBypassReading.Slot]) -> [InsertBypassReading.Slot] {
            slots.map { $0.index == slot ? .init(index: $0.index, status: $0.status, name: $0.name, bypassed: nil) : $0 }
        }
        return masked(before.slots) == masked(after.slots)
    }

    /// What differs between two readings besides the target slot's bypass: the evidence a
    /// readback_mismatch carries, so the changed strip part is named, not guessed.
    static func insertBypassDifferences(_ before: InsertBypassReading, _ after: InsertBypassReading, slot: Int) -> [String: Any] {
        var out: [String: Any] = [:]
        if before.slotElements.count != after.slotElements.count
            || !zip(before.slotElements, after.slotElements).allSatisfy({ CFEqual($0, $1) }) { out["slot_elements_changed"] = true }
        if let b = before.control, let a = after.control { if !CFEqual(b, a) { out["control_changed"] = true } }
        else { out["control_changed"] = true }
        if before.sends != after.sends { out["sends_changed"] = true }
        if before.output != after.output { out["output_changed"] = true }
        let peers = zip(before.slots, after.slots).filter { b, a in
            b.index != a.index || b.status != a.status || b.name != a.name || (b.index != slot && b.bypassed != a.bypassed)
        }
        if !peers.isEmpty || before.slots.count != after.slots.count {
            out["slots_changed"] = peers.map { b, a -> [String: Any] in
                ["index": b.index, "before": "\(b.status)|\(b.name ?? "nil")|\(b.bypassed.map { "\($0)" } ?? "nil")",
                 "after": "\(a.status)|\(a.name ?? "nil")|\(a.bypassed.map { "\($0)" } ?? "nil")"]
            }
        }
        if before.otherControls != after.otherControls {
            let gone = before.otherControls.filter { !after.otherControls.contains($0) }
            let new = after.otherControls.filter { !before.otherControls.contains($0) }
            out["other_controls_before"] = Array(gone.prefix(8))
            out["other_controls_after"] = Array(new.prefix(8))
        }
        return out
    }

    /// `plugins.set_bypass_verified`: set one insert slot's bypass on the bound physical strip.
    /// The write is one AXPress on that slot's own toggle; the result is read back from the strip.
    static func insertBypassVerified(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        read: ((Int) -> InsertBypassReading?)? = nil,
        press: ((AXUIElement) -> Bool)? = nil,
        transportStopped: (() -> Bool?)? = nil
    ) async -> ChannelResult {
        var extras: [String: Any] = ["operation": "plugins.set_bypass_verified", "write_attempted": false]
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras))
        }
        guard params.keys.allSatisfy({ ["slot", "bypassed"].contains($0) }),
              let slot = params["slot"].flatMap(Int.init), slot >= 0,
              let desiredText = params["bypassed"], ["true", "false"].contains(desiredText) else {
            return refuse(.invalidParams, "A nonnegative insert slot and a literal Boolean bypassed are required.")
        }
        let desired = desiredText == "true"
        extras["slot"] = slot
        // The production reader keeps the reason of its last failed read for the refusal.
        final class LastFailure { var value: InsertBypassReadFailure? }
        let lastFailure = LastFailure()
        let read = read ?? { slot in
            switch readInsertBypassChecked(slot: slot, runtime: runtime) {
            case .reading(let reading): lastFailure.value = nil; return reading
            case .failed(let failure): lastFailure.value = failure; return nil
            }
        }
        func unreadStrip(_ hint: String) -> String {
            guard let failure = lastFailure.value else { return hint }
            extras["read_failure"] = failure.payload
            return hint + " Failed check: \(failure.check)."
        }
        let press = press ?? { element in
            if case .success = AXHelpers.performActionResult(element, kAXPressAction as String, runtime: runtime.ax) { return true }
            return false
        }
        let transportStopped = transportStopped ?? {
            let playing = AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportPlayControl, runtime: runtime)
            let recording = AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportRecordControl, runtime: runtime)
            guard let playing, let recording else { return nil }
            return !playing && !recording
        }
        guard let before = read(slot) else {
            return refuse(.readbackUnavailable, unreadStrip(
                "The bound strip is not the live one, or its insert slots, sends and I/O did not all read."))
        }
        guard let target = before.slots.first(where: { $0.index == slot }), target.status != "empty" else {
            return refuse(.elementNotFound, "Insert slot \(slot) is not an occupied insert on this strip.")
        }
        extras["plugin"] = target.name ?? NSNull()
        guard let control = before.control, let current = before.value else {
            return refuse(.readbackUnavailable, "The slot's bypass toggle did not read.")
        }
        extras["before"] = current; extras["bypassed"] = current
        if current == desired {
            extras["changed"] = false; extras["verify_source"] = "ax_insert_slot_bypass_checkbox"
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        // A write is judged against every peer, so each occupied peer's bypass must have read.
        guard before.slots.allSatisfy({ $0.index == slot || $0.status == "empty" || $0.bypassed != nil }) else {
            return refuse(.readbackUnavailable, "Another insert slot's bypass did not read; the strip cannot be compared.")
        }
        func stoppedOrRefusal() -> ChannelResult? {
            guard let stopped = transportStopped() else { return refuse(.transportStateUnknown, "Stopped transport must be observed.") }
            return stopped ? nil : refuse(.unsupportedState, "Bypass changes require stopped transport.")
        }
        if let refusal = stoppedOrRefusal() { return refusal }
        // The element pressed is the one read: the deciding read must hold the same strip, slot
        // elements and toggle, and transport is observed again after it, at the action boundary.
        guard let deciding = read(slot), let decidingControl = deciding.control, CFEqual(decidingControl, control),
              deciding.value == current, insertBypassOnlyTargetChanged(before, deciding, slot: slot) else {
            return refuse(.staleSnapshot, unreadStrip("The strip changed before the press."))
        }
        if let refusal = stoppedOrRefusal() { return refusal }
        // The deadline effect is claimed again here, at the press, after every final check: a timeout
        // that won while those reads ran forbids the press (as the send-bypass writer does).
        guard !Task.isCancelled, OperationTraceContext.claimDeadlineEffect("plugin_insert_bypass_press") else {
            return refuse(.operationTimeout, "The operation deadline passed before the press; nothing was pressed.")
        }
        extras["write_attempted"] = true
        let pressed = press(control)
        extras["press_succeeded"] = pressed
        guard pressed else {
            // A failed press may not be credited with any change seen afterwards.
            extras["bypassed"] = read(slot)?.value ?? NSNull()
            extras["hint"] = "The press was not acknowledged; any later value is not attributed to this request."
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        var after = read(slot)
        // The press is acknowledged before its value lands: measured live (ko, Logic 13.0) the first
        // read after un-bypassing still showed bypassed. Re-read for up to one second; never press again.
        var settleReads = 0
        while after?.value != desired, settleReads < 10 {
            settleReads += 1
            try? await Task.sleep(nanoseconds: 100_000_000)
            after = read(slot)
        }
        guard let after, let observed = after.value else {
            extras["bypassed"] = NSNull()
            extras["hint"] = unreadStrip("The slot's bypass did not read back after the press; no inverse was attempted.")
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        extras["bypassed"] = observed
        // Peers were sampled before the target within `after`; one more read must agree with it, so
        // State A never certifies a combination of peer and target values that did not coexist.
        let confirm = read(slot)
        let othersUnchanged = insertBypassOnlyTargetChanged(before, after, slot: slot)
            && confirm.map { $0.value == observed && insertBypassOnlyTargetChanged(before, $0, slot: slot) } == true
        extras["other_slots_sends_and_io_unchanged"] = othersUnchanged
        if !othersUnchanged {
            let differing = insertBypassOnlyTargetChanged(before, after, slot: slot) ? (confirm ?? after) : after
            extras["strip_differences"] = insertBypassDifferences(before, differing, slot: slot)
        }
        guard othersUnchanged, observed == desired else {
            extras["hint"] = othersUnchanged ? "The slot's bypass did not take the requested value."
                : "Something other than this slot's bypass changed on the strip, or the slot is no longer the same element."
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        extras["changed"] = true; extras["verify_source"] = "ax_insert_slot_bypass_checkbox"
        return .success(HonestContract.encodeStateA(extras: extras))
    }
}
