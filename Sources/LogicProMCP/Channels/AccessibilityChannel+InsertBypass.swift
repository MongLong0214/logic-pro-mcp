@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// One read of the bound Mixer strip for `plugins.set_bypass_verified` (#1694).
    ///
    /// The target is the insert slot at a physical position, held as its AX element. Nothing here
    /// keys on the plug-in's name: two copies of one plug-in on a strip are two elements (#726).
    struct InsertBypassReading {
        struct Slot: Equatable {
            let index: Int
            let status: String
            let name: String?
            let bypassed: Bool?
        }
        let slotElements: [AXUIElement]
        let slots: [Slot]
        /// The target slot's own bypass toggle and its value; nil when the slot is not an occupied
        /// insert with a readable toggle.
        let control: AXUIElement?
        let value: Bool?
        let sends: [SendSlotObservation]
        /// Raw role/description/title/string-value of every strip child that is not an insert slot
        /// (the I/O, send and fader controls), so a change to routing shows as a difference.
        let otherControls: [String]
    }

    /// Reads the strip in `AXMixerStripBinding.current`. Nil when any part did not read: an unread
    /// strip is unknown, never an empty one.
    static func readInsertBypass(slot: Int, runtime: AXLogicProElements.Runtime) -> InsertBypassReading? {
        guard let physical = AXMixerStripBinding.current,
              let children = AXLogicProElements.childrenIfRead(physical.strip, runtime: runtime.ax),
              let sends = AXLogicProElements.sendSlotObservations(in: physical.strip, runtime: runtime.ax) else { return nil }
        let inserts = AXLogicProElements.audioPluginInsertSlots(children: children, runtime: runtime.ax)
        guard !inserts.contains(where: { $0.readStatus == .unclassified }) else { return nil }
        let target = inserts.first(where: { $0.index == slot && $0.occupied })
        let control = target.flatMap { AXLogicProElements.pluginSlotBypassControl($0.element, runtime: runtime.ax) }
        let others = children.filter { child in !inserts.contains(where: { CFEqual($0.element, child) }) }.map { child in
            let value: String? = AXHelpers.getAttribute(child, kAXValueAttribute as String, runtime: runtime.ax)
            return [AXHelpers.getRole(child, runtime: runtime.ax), AXHelpers.getDescription(child, runtime: runtime.ax),
                    AXHelpers.getTitle(child, runtime: runtime.ax), value].map { $0 ?? "" }.joined(separator: "|")
        }
        return InsertBypassReading(
            slotElements: inserts.map(\.element),
            slots: inserts.map { .init(index: $0.index, status: $0.readStatus.rawValue, name: $0.name, bypassed: $0.isBypassed) },
            control: control,
            value: control.flatMap { AXValueExtractors.extractButtonState($0, runtime: runtime.ax) },
            sends: sends, otherControls: others)
    }

    /// True when `after` is the same strip as `before` with every slot held by the same element,
    /// and nothing but the target slot's bypass differs.
    static func insertBypassOnlyTargetChanged(_ before: InsertBypassReading, _ after: InsertBypassReading, slot: Int) -> Bool {
        guard before.slotElements.count == after.slotElements.count,
              zip(before.slotElements, after.slotElements).allSatisfy({ CFEqual($0, $1) }),
              let beforeControl = before.control, let afterControl = after.control, CFEqual(beforeControl, afterControl),
              before.sends == after.sends, before.otherControls == after.otherControls else { return false }
        func masked(_ slots: [InsertBypassReading.Slot]) -> [InsertBypassReading.Slot] {
            slots.map { $0.index == slot ? .init(index: $0.index, status: $0.status, name: $0.name, bypassed: nil) : $0 }
        }
        return masked(before.slots) == masked(after.slots)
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
        let read = read ?? { readInsertBypass(slot: $0, runtime: runtime) }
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
            return refuse(.readbackUnavailable, "The bound strip's insert slots, sends and I/O did not all read.")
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
        guard let stopped = transportStopped() else {
            return refuse(.transportStateUnknown, "Stopped transport must be observed.")
        }
        guard stopped else { return refuse(.unsupportedState, "Bypass changes require stopped transport.") }
        // The element pressed is the one read; a second read just before the press must still agree.
        guard let deciding = read(slot), let decidingControl = deciding.control, CFEqual(decidingControl, control),
              deciding.value == current, insertBypassOnlyTargetChanged(before, deciding, slot: slot) else {
            return refuse(.staleSnapshot, "The strip changed before the press.")
        }
        extras["write_attempted"] = true
        extras["press_succeeded"] = press(control)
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
            extras["hint"] = "The slot's bypass did not read back after the press; no inverse was attempted."
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        extras["bypassed"] = observed
        let othersUnchanged = insertBypassOnlyTargetChanged(before, after, slot: slot)
        extras["other_slots_sends_and_io_unchanged"] = othersUnchanged
        guard othersUnchanged, observed == desired else {
            extras["hint"] = othersUnchanged ? "The slot's bypass did not take the requested value."
                : "Something other than this slot's bypass changed on the strip, or the slot is no longer the same element."
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        extras["changed"] = true; extras["verify_source"] = "ax_insert_slot_bypass_checkbox"
        return .success(HonestContract.encodeStateA(extras: extras))
    }
}
