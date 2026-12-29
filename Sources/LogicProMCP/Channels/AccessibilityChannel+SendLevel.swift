@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// One spelling per level, for comparing a request with what Logic writes: `-6.0` is `-6`.
    static func sendLevelToken(_ text: String) -> String? {
        level(text).map { $0 == -.infinity ? "-∞" : String(format: "%g", $0) }
    }

    /// Everything on the strip's sends but the level of send `ordinal`.
    private static func sendsBesideLevel(_ slots: [SendSlotObservation], ordinal: Int) -> [SendSlotObservation] {
        slots.map { slot in
            var slot = slot
            if slot.ordinal == ordinal { slot.levelRaw = nil; slot.levelDescription = nil }
            return slot
        }
    }

    /// Moves the level knob of one send on the strip a `mix_` reference holds. The knob is an element
    /// of that send and Logic writes its level on it, so only a strip without Help needs a menu proof.
    static func setSendLevelVerified(params: [String: String], runtime: AXLogicProElements.Runtime) async -> ChannelResult {
        var extras: [String: Any] = ["operation": "mixer.set_send_level_verified", "write_attempted": false]
        func refused(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras))
        }
        func unverified(_ reason: HonestContract.UncertainReason, _ hint: String) -> ChannelResult {
            extras["hint"] = hint
            return .success(HonestContract.encodeStateB(reason: reason, extras: extras))
        }
        guard params.keys.allSatisfy({ ["ordinal", "level_db", "expected_current"].contains($0) }),
              let ordinal = params["ordinal"].flatMap(Int.init), ordinal >= 0,
              let target = params["level_db"].flatMap(level), let desired = params["level_db"].flatMap(sendLevelToken),
              let expected = params["expected_current"].flatMap(sendLevelToken) else {
            return refused(.invalidParams, "level_db and expected_current are levels as Logic writes them, such as -6.0 or -∞.")
        }
        extras["send_ordinal"] = ordinal
        if let refusal = levelBetweenSteps(target, on: .send, extras: extras) { return refusal }
        func owned() -> Bool { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil }
        guard owned(), let physical = AXMixerStripBinding.current, physical.currentIndex(runtime: runtime) != nil else {
            return refused(.staleTargetReference, "The referenced Mixer strip is no longer in its project; nothing was moved.")
        }
        // An undo record compares strips without the levels of several Sends, so there only a lone Send is written.
        let readsRows = sendLevelChangeObserver == nil
        func census() -> (slots: [SendSlotObservation], control: AXLogicProElements.AssignedSendMenuControl, knob: AXUIElement)? {
            guard let read = AXLogicProElements.sendLevelCensus(in: physical.strip, runtime: runtime.ax) else { return nil }
            let own = read.controls.filter { $0.ordinal == ordinal }
            guard own.count == 1, let control = own.first, let knob = readsRows ? read.knobs[ordinal] : control.level,
                  read.controls.filter({ CFEqual($0.list, control.list) }).count == 1 else { return nil }
            return (read.slots, control, knob)
        }
        guard let start = census() else {
            return refused(.readbackUnavailable, "Send \(ordinal) of this strip shows no level knob of its own; nothing was moved.")
        }
        let slots = start.slots, control = start.control, knob = start.knob
        func holds(_ now: AXLogicProElements.AssignedSendMenuControl, _ nowKnob: AXUIElement) -> Bool {
            control.matches(now) && CFEqual(knob, nowKnob)
        }
        guard let slot = slots.first(where: { $0.ordinal == ordinal }),
              let raw = slot.levelRaw, raw.isFinite,
              let display = slot.levelDescription, let current = sendLevelToken(display) else {
            return refused(.readbackUnavailable, "Send \(ordinal) of this strip shows no level knob of its own with a level; nothing was moved.")
        }
        extras["before"] = display
        extras["level_db"] = slot.levelDB
        extras["level_raw"] = raw
        extras["verify_source"] = "ax_send_level_display"
        guard expected == current else {
            return refused(.staleSnapshot, "The send stands at \(display), not at expected_current; nothing was moved.")
        }
        if desired != current {
            guard let children = AXLogicProElements.childrenIfRead(physical.strip, runtime: runtime.ax),
                  let proof = AXLogicProElements.StripSlots(children, runtime: runtime.ax) else {
                return refused(.readbackUnavailable, "Cannot verify the send strip.")
            }
            if proof.positions != nil {
                if runtime.observeFrontmost != nil {
                    guard let logic = runtime.logicProPID(), runtime.focusedApplicationPID() == logic else {
                        return refused(.readbackUnavailable, "Cannot open a Send menu while Logic lacks keyboard focus.")
                    }
                }
                let reading = await getOutputObservation(runtime: runtime, sendOrdinal: ordinal,
                    requiringOriginalSendControl: control)
                guard reading.assignment != nil, reading.sendNonRoutingChecks != nil,
                      reading.sendControl.map(control.matches) == true,
                      let now = census(), now.slots == slots, holds(now.control, now.knob) else {
                    return refused(.readbackUnavailable, "Cannot confirm this knob’s Send menu.")
                }
            }
        }
        var stop: String?
        let result = stepSlider(knob, runtime: runtime.ax,
            isCurrent: {
                owned() && physical.currentIndex(runtime: runtime) != nil
                    && census().map { holds($0.control, $0.knob) } == true
            },
            expectedStart: .init(raw: raw, text: display), sendTarget: target,
            onStop: { stop = stop ?? $0 }, willMove: { extras["write_attempted"] = true },
            distance: { desired == current ? 0 : levelDistance(from: $0.text, to: target) })
        if desired == current {
            guard case .reached(let reading) = result, reading.raw == raw, reading.text == display,
                  census()?.slots == slots else {
                return refused(.staleSnapshot, "The send level did not hold. Nothing was moved.")
            }
            extras["changed"] = false
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        guard extras["write_attempted"] as? Bool == true else {
            return refused(.staleSnapshot, "The strip or its send knob changed before the first move; nothing was moved.")
        }
        // Read again from the strip: the same knob in the same send, and nothing else on the sends moved.
        extras["level_db"] = NSNull(); extras["level_raw"] = NSNull(); extras["changed"] = NSNull()
        guard owned(), physical.currentIndex(runtime: runtime) != nil,
              let end = census(), holds(end.control, end.knob), case let after = end.slots,
              sendsBesideLevel(after, ordinal: ordinal) == sendsBesideLevel(slots, ordinal: ordinal),
              let landed = after.first(where: { $0.ordinal == ordinal }), let text = landed.levelDescription else {
            return unverified(.readbackUnavailable, "The knob was moved, but the strip or its sends no longer read as before. Read the level again.")
        }
        extras["level_db"] = landed.levelDB ?? NSNull()
        extras["level_raw"] = landed.levelRaw ?? NSNull()
        extras["changed"] = text != display
        guard case .reached(let reading) = result, reading.raw == landed.levelRaw,
              reading.text == text, sendLevelToken(text) == desired else {
            if let pair = result.neighbours {
                extras["neighbouring_levels"] = pair
                return unverified(.readbackMismatch, "The send stepped between " + pair.joined(separator: " and ") + " dB.")
            }
            extras["level_stop"] = stop ?? "level_readback"
            return unverified(.readbackMismatch, "The knob did not move on to the requested level.")
        }
        if let observer = sendLevelChangeObserver {
            guard let pair = AXMixerStripBinding.outputAssociation, pair.strip.matches(physical),
                  let snapshot = await readSendBypassSnapshot(ordinal: ordinal, runtime: runtime), snapshot.slots == after,
                  let observation = HeldSelectionAssociation(window: pair.strip.window, logic: runtime,
                    expectedProject: nil, requiresProjectReference: false, allowsSelectedChildRailEntry: true,
                    allowsMixerGroupEntry: true, retainedMixerSource: pair.strip) else {
                return unverified(.readbackUnavailable, "The level is set, but the evidence for undoing it was not complete.")
            }
            let peers = snapshot.population.compactMap { AXLogicProElements.sendSlotObservations(in: $0, runtime: runtime.ax) }
            let proof = ChangedSendLevelObservation(pair: pair, snapshot: snapshot, peerFootprints: peers,
                                                    before: current, after: desired, observation: observation)
            guard proof.permits() else {
                return unverified(.readbackUnavailable, "The level is set, but the strip or a neighbour changed before it was recorded.")
            }
            observer(proof)
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }
}
