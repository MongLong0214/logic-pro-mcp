@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    @TaskLocal static var sendRemovalObserver: (@Sendable (RemovedSendObservation) -> Void)?
    @TaskLocal static var sendChangeObserver: (@Sendable (ChangedSendObservation) -> Void)?

    /// Finite occupied-route changes that can publish an actual native inverse capsule.
    /// A typed pair alone grants no action or ownership; the native boundary proves both.
    static func supportsOccupiedSendChange(before: OutputAssignment, after: OutputAssignment) -> Bool {
        switch (before, after) {
        case (.stereoOutput, .bus), (.stereoOutput, .physical), (.physical, .stereoOutput),
             (.bus, .stereoOutput): true
        case (.bus(let original), .bus(let requested)): original != requested
        default: false
        }
    }

    /// Native occupied-slot custody after one independently verified change.
    /// The prior checked destination is inverse data, not permission to act.
    struct ChangedSendObservation: @unchecked Sendable {
        let source: OriginalHeaderSourceRenewal
        let control: AXLogicProElements.AssignedSendMenuControl
        let footprint: [SendSlotObservation]
        let checkedBefore: OutputAssignment
        let checkedAfter: OutputAssignment
        let nonRoutingChecks: [String]
        let population: [AXUIElement]

        static func protectedSlots(_ slots: [SendSlotObservation], ordinal: Int) -> [SendSlotObservation] {
            slots.map { slot in
                var result = slot
                if result.ordinal == ordinal { result.destinationDisplay = nil }
                return result
            }
        }

        /// Continue only the already-verified effect through its owned Input
        /// read. Checked destination/mode remain historical expectations, not
        /// a fresh observation: the deciding inverse popup must corroborate
        /// both before any leaf action. The caller retains this current capsule
        /// before the Input read; labels, ordinals and read custody cannot create it.
        func continuingForDecidingInverse(after renewal: OriginalHeaderSourceRenewal,
                        control current: AXLogicProElements.AssignedSendMenuControl,
                        slots: [SendSlotObservation], runtime: AXLogicProElements.Runtime) -> Self? {
            guard case .bus = checkedBefore,
                  AccessibilityChannel.supportsOccupiedSendChange(before: checkedBefore, after: checkedAfter),
                  renewal.original.matches(source.pair.strip), renewal.originalTrack.matches(source.pair.track),
                  renewal.observation.effects.restoration == "restored", renewal.permits(runtime: runtime),
                  current.ordinal == control.ordinal,
                  AccessibilityChannel.singletonSend(in: slots)?.ordinal == current.ordinal,
                  Self.protectedSlots(slots, ordinal: control.ordinal)
                    == Self.protectedSlots(footprint, ordinal: control.ordinal) else { return nil }
            let continued = Self(source: renewal, control: current, footprint: slots,
                checkedBefore: checkedBefore, checkedAfter: checkedAfter, nonRoutingChecks: nonRoutingChecks,
                population: renewal.observation.strips)
            return continued.permits(runtime: runtime) ? continued : nil
        }

        func permits(runtime: AXLogicProElements.Runtime, ownedPopup: AXUIElement? = nil) -> Bool {
            // Role/Children samples inside the control scan can observe scope
            // loss. Its later bookend cannot authorize intervening Help reads.
            let outer = AXHelpers.HelpReadGuard.current
            return AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: true, stop: {
                outer?.permits() == false || !(ownedPopup.map {
                    source.observation.permitsOwnedPopupRead($0)
                } ?? source.observation.permitsRead())
            })) {
                var controls: [AXLogicProElements.AssignedSendMenuControl] = []
                guard source.permits(runtime: runtime, ownedPopup: ownedPopup),
                      // One complete current walk supplies both the physical
                      // control and its protected values; neither is an old receipt.
                      let slots = AXLogicProElements.sendSlotObservations(in: source.pair.strip.strip,
                        runtime: runtime.ax, observingAssignedGroup: { controls.append($0) }),
                      slots.indices.contains(control.ordinal), slots[control.ordinal].ordinal == control.ordinal,
                      slots[control.ordinal].state == .occupiedUnknownDestination,
                      controls.filter({ $0.ordinal == control.ordinal }).count == 1,
                      let current = controls.first(where: { $0.ordinal == control.ordinal }),
                      controls.filter({ CFEqual($0.list, current.list) }).count == 1, control.matches(current),
                      Self.protectedSlots(slots, ordinal: control.ordinal)
                        == Self.protectedSlots(footprint, ordinal: control.ordinal),
                      let census = removalCensus(source.pair.strip, runtime: runtime), census.count == population.count,
                      zip(census, population).allSatisfy({ CFEqual($0, $1) }) else { return false }
                return source.permits(runtime: runtime, ownedPopup: ownedPopup)
            }
        }
    }

    static func restoreChangedSendObservation(_ changed: ChangedSendObservation,
        runtime: AXLogicProElements.Runtime, timing: OutputAssignmentTiming? = nil) async -> CheckedOutputReading {
        await restoreAssignedSendThroughRetainedOccupied(changed, runtime: runtime, timing: timing)
    }

    /// Immutable native handles for the source/control actually recreated by
    /// the owned inverse. Neither JSON nor a newly found singleton can recreate it.
    struct RestoredSendObservation: @unchecked Sendable {
        let source: OriginalHeaderSourceRenewal
        let control: AXLogicProElements.AssignedSendMenuControl
        let population: [AXUIElement]

        func permits(runtime: AXLogicProElements.Runtime) -> Bool {
            let outer = AXHelpers.HelpReadGuard.current
            return AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: true, stop: {
                outer?.permits() == false || !source.observation.permitsRead()
            })) {
                guard source.permits(runtime: runtime),
                      let current = AXLogicProElements.assignedSendMenuControl(in: source.pair.strip.strip,
                        ordinal: control.ordinal, runtime: runtime.ax), control.matches(current),
                      let census = removalCensus(source.pair.strip, runtime: runtime), census.count == population.count,
                      zip(census, population).allSatisfy({ CFEqual($0, $1) }) else { return false }
                return source.permits(runtime: runtime)
            }
        }
    }

    /// Immutable native handles confined to the existing owned request's
    /// lifetime. Sendability is not action authority: every use must renew the
    /// source and exact empty control. No JSON receipt can construct this proof.
    struct RemovedSendObservation: @unchecked Sendable {
        let source: OriginalHeaderSourceRenewal
        let empty: AXLogicProElements.EmptySendMenuControl
        let before: SendSlotObservation
        let checkedDestination: OutputAssignment
        let nonRoutingChecks: [String]
        let population: [AXUIElement]

        func permits(runtime: AXLogicProElements.Runtime) -> Bool {
            guard source.permits(runtime: runtime),
                  let current = soleEmptySend(in: source.pair.strip.strip, runtime: runtime.ax),
                  empty.matches(current),
                  let currentPopulation = removalCensus(source.pair.strip, runtime: runtime),
                  currentPopulation.count == population.count,
                  zip(currentPopulation, population).allSatisfy({ CFEqual($0, $1) }) else { return false }
            return source.permits(runtime: runtime)
        }
    }

    /// Explicit internal inverse consumes a native request-local removal proof,
    /// never a freshly published reference or a caller's JSON assertion.
    static func restoreRemovedSendObservation(_ removed: RemovedSendObservation,
        runtime: AXLogicProElements.Runtime, timing: OutputAssignmentTiming? = nil) async -> CheckedOutputReading {
        await restoreAssignedSendThroughRetainedEmpty(removed, runtime: runtime, timing: timing)
    }

    static func isSendRemovalTitle(_ title: String) -> Bool { AXLocalePolicy.noSendTitles.contains(title) }
    /// The empty Send row Logic fills next on a strip with no occupied Send.
    ///
    /// #1618, measured on Logic 13.0 (7801), ko: once any strip in a project has a Send, Logic pads
    /// every other strip to two empty Send rows. Pressing the last empty row creates the Send in that
    /// row and leaves every other strip unchanged, the same as the single-row case. Pressing the first
    /// row inserted a Send above and padded every strip to three rows. A strip with an occupied Send,
    /// or with any row that did not read as empty, has no such row.
    static func soleEmptySend(in strip: AXUIElement, ordinal: Int? = nil, runtime: AXHelpers.Runtime)
        -> AXLogicProElements.EmptySendMenuControl? {
        var controls: [AXLogicProElements.EmptySendMenuControl] = []
        guard let slots = AXLogicProElements.sendSlotObservations(in: strip, runtime: runtime,
            observingEmptySlot: { controls.append($0) }), !slots.isEmpty,
              ordinal == nil || slots.last?.ordinal == ordinal,
              slots.allSatisfy({ $0.state == .observedEmpty }), controls.count == slots.count else { return nil }
        return controls[controls.count - 1]
    }

    /// Padding may grow independently of the one occupied row. Every row
    /// still needs a unique census ordinal and a positive state.
    static func singletonSend(in slots: [SendSlotObservation]) -> SendSlotObservation? {
        guard slots.indices.allSatisfy({ slots[$0].ordinal == $0 }),
              slots.allSatisfy({ $0.state == .observedEmpty || $0.state == .occupiedUnknownDestination }) else { return nil }
        let occupied = slots.filter { $0.state == .occupiedUnknownDestination }
        return occupied.count == 1 ? occupied[0] : nil
    }

    /// Keep the native menu control unchanged (its level is nil for a cluster).
    /// Every sample pairs the knobs again, including after a pre-fader side switch.
    final class SendRows {
        let slots: [SendSlotObservation]
        let controls: [AXLogicProElements.AssignedSendMenuControl]
        let knobs: [Int: AXUIElement]

        init?(_ strip: AXUIElement, runtime: AXHelpers.Runtime) {
            guard let read = AXLogicProElements.sendLevelCensus(in: strip, runtime: runtime),
                  read.slots.indices.allSatisfy({ read.slots[$0].ordinal == $0 }) else { return nil }
            for slot in read.slots where slot.state != .observedEmpty {
                guard slot.state == .occupiedUnknownDestination, slot.destinationDisplay != nil,
                      slot.bypassed != nil, slot.levelRaw?.isFinite == true, read.knobs[slot.ordinal] != nil,
                      read.controls.filter({ $0.ordinal == slot.ordinal }).count == 1 else { return nil }
            }
            slots = read.slots
            controls = read.controls
            knobs = read.knobs
        }

        func agrees(with unpaired: [SendSlotObservation]?) -> Bool {
            guard let unpaired, unpaired.count == slots.count else { return false }
            return zip(slots, unpaired).allSatisfy { paired, original in
                var projected = paired
                if original.levelRaw == nil {
                    projected.levelRaw = nil
                    projected.levelDescription = nil
                }
                return projected == original
            }
        }

        func target(_ ordinal: Int) -> AXLogicProElements.AssignedSendMenuControl? {
            guard let control = controls.first(where: { $0.ordinal == ordinal }),
                  controls.filter({ CFEqual($0.list, control.list) }).count == 1 else { return nil }
            return control
        }

        // The ordinal alone cannot distinguish equal Sends across a redraw.
        static func distinguishable(_ slots: [SendSlotObservation], ordinal: Int) -> Bool {
            guard slots.indices.contains(ordinal), slots[ordinal].state == .occupiedUnknownDestination else { return false }
            return slots.allSatisfy { slot in
                let target = slots[ordinal]
                return slot.ordinal == ordinal || slot.destinationDisplay != target.destinationDisplay
                    || slot.bypassed != target.bypassed || slot.levelRaw != target.levelRaw
            }
        }

        /// Only the named Send is gone: the others keep every value and their order. Empty rows count for nothing. Logic
        /// keeps one where a Send was, and takes such rows away together with the next one (13.0.1, 12-29).
        static func removed(_ ordinal: Int, from before: [SendSlotObservation], to after: [SendSlotObservation]) -> Bool {
            guard distinguishable(before, ordinal: ordinal) else { return false }
            func others(_ slots: [SendSlotObservation], without removed: Int?) -> [SendSlotObservation] {
                slots.filter { $0.state != .observedEmpty && $0.ordinal != removed }.enumerated().map { place, slot in
                    var slot = slot
                    slot.ordinal = place
                    return slot
                }
            }
            return others(before, without: ordinal) == others(after, without: nil)
        }
    }

    /// A singleton becomes empty. With neighbours, prove just the named deletion.
    /// No old slot ordinal is rebound and no inverse is inferred from this receipt.
    static func finishSendRemoval(original: AXMixerStripBinding.Binding,
        mixerBefore: HeldSelectionAssociation.MixerViewportGeometry?,
        focusBaseline: HeldSelectionAssociation.OriginalHeaderFocusBaseline? = nil, formats: RouteFormats?, before: [SendSlotObservation],
        removingOrdinal: Int?, checkedBefore: OutputAssignment, nonRoutingChecks: [String],
        population: [AXUIElement], extras initial: [String: Any], runtime: AXLogicProElements.Runtime)
        async -> CheckedOutputReading {
        var extras = initial
        func uncertain(_ hint: String) -> CheckedOutputReading {
            extras["hint"] = hint
            return .init(result: .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)), assignment: nil)
        }
        let originalSlot: SendSlotObservation?
        if let removingOrdinal { originalSlot = before.first { $0.ordinal == removingOrdinal } }
        else { originalSlot = singletonSend(in: before) }
        guard let occupiedBefore = originalSlot, occupiedBefore.state == .occupiedUnknownDestination,
              let pair = AXMixerStripBinding.outputAssociation, pair.strip.matches(original),
              let census = removalCensus(original, runtime: runtime) else {
            return uncertain("Removal has no complete Send footprint and retained-original-header renewal authority.")
        }
        let originalCount = census.filter { CFEqual($0, original.strip) }.count
        guard originalCount <= 1, originalCount == 0 || original.currentIndex(runtime: runtime) != nil else {
            return uncertain("Removal lost unique current custody of its surviving original physical source.")
        }
        // No Send may retire the occupied controls without retiring their strip.
        // Re-observe the retained original header with the same owned inverse;
        // a surviving source must still be that exact original CF/path.
        let renewal = await renewSourceThroughOriginalHeader(pair, original: original, runtime: runtime,
            selectedHeaderRequired: false,
            sourceDisposition: originalCount == 1 ? .survivingOriginal : .retiredOriginal,
            restoringMixerGeometry: mixerBefore, observingPeerHeaders: [],
            recoveringRetiredFocusFrom: originalCount == 0 ? focusBaseline?.stillFocused(runtime: runtime) : nil)
        extras["ui_effects"] = uiEffects(of: renewal.effects, mixerBefore: mixerBefore)
        guard let source = renewal.source, source.permits(runtime: runtime),
              originalCount == 0 || source.pair.strip.matches(original) else {
            return uncertain("Removal lost the original source during renewal.")
        }
        let strip = source.pair.strip.strip
        let expected = population.map { CFEqual($0, original.strip) ? strip : $0 }
        let rows = removingOrdinal == nil ? nil : SendRows(strip, runtime: runtime.ax)
        let empty = removingOrdinal == nil ? soleEmptySend(in: strip, runtime: runtime.ax) : nil
        guard let finalPopulation = removalCensus(original, runtime: runtime),
              finalPopulation.count == expected.count,
              zip(finalPopulation, expected).allSatisfy({ CFEqual($0, $1) }) else {
            return uncertain("The physical population changed during removal.")
        }
        func recordRemoval(_ state: String) {
            extras["after"] = ["state": state]
            extras["changed"] = true; extras["strip_count_after"] = finalPopulation.count
            extras["source_renewal"] = source.pair.source; extras["reference_reread_required"] = true
            extras["source_index_after"] = source.index
            extras["original_source_survived"] = originalCount == 1
            extras["verify_source"] = "ax_complete_send_census"; extras["snapshot_atomic"] = false
        }
        if let removingOrdinal {
            guard SendRows.distinguishable(before, ordinal: removingOrdinal) else {
                return uncertain("The removed Send was indistinguishable from another Send before redraw.")
            }
            guard let rows, SendRows.removed(removingOrdinal, from: before, to: rows.slots),
                  formats?.matches(strip, runtime: runtime.ax, extras: &extras) != false,
                  SendRows(strip, runtime: runtime.ax)?.slots == rows.slots, source.permits(runtime: runtime) else {
                return uncertain("The remaining Sends did not retain their values and order on the renewed source.")
            }
            recordRemoval("no_send")
            return .init(result: .success(HonestContract.encodeStateA(extras: extras)), assignment: nil)
        }
        guard let empty, let finalEmpty = soleEmptySend(in: strip, runtime: runtime.ax),
              empty.matches(finalEmpty), source.permits(runtime: runtime) else {
            return uncertain("Empty anchor or original source changed after removal.")
        }
        recordRemoval("observed_empty")
        let proof = RemovedSendObservation(source: source, empty: finalEmpty,
            before: occupiedBefore,
            checkedDestination: checkedBefore, nonRoutingChecks: nonRoutingChecks, population: finalPopulation)
        guard proof.permits(runtime: runtime) else {
            return uncertain("The removal proof lost its current native empty binding before publication.")
        }
        guard formats?.matches(source.pair.strip.strip, runtime: runtime.ax, extras: &extras) != false else {
            return uncertain("The renewed Send source format could not be verified. Stop dependent writes.")
        }
        sendRemovalObserver?(proof)
        return .init(result: .success(HonestContract.encodeStateA(extras: extras)), assignment: nil,
            removedSend: proof)
    }

    private static func removalCensus(_ source: AXMixerStripBinding.Binding,
        runtime: AXLogicProElements.Runtime) -> [AXUIElement]? {
        AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: source.mixer, runtime: runtime.ax)?.strips
    }

    /// Fresh creation starts from native empty custody, not inverse data. A
    /// complete singleton after-census supplies its new control/ordinal; none
    /// of the new send's level, bypass or mode is inferred from the empty slot.
    static func finishFreshSendCreation(original: AXMixerStripBinding.Binding,
        mixerBefore: HeldSelectionAssociation.MixerViewportGeometry?,
        focusBaseline: HeldSelectionAssociation.OriginalHeaderFocusBaseline? = nil,
        population: [AXUIElement], peerSlots: [[SendSlotObservation]], formats: RouteFormats? = nil, extras initial: [String: Any],
        runtime: AXLogicProElements.Runtime, timing: OutputAssignmentTiming?) async -> CheckedOutputReading {
        var extras = initial
        func uncertain(_ hint: String) -> CheckedOutputReading {
            extras["hint"] = hint
            return .init(result: .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)), assignment: nil)
        }
        guard let pair = AXMixerStripBinding.outputAssociation, pair.strip.matches(original),
              let census = removalCensus(original, runtime: runtime), peerSlots.count == population.count else {
            return uncertain("Fresh creation lost its original-header or complete physical census.")
        }
        let surviving = census.filter { CFEqual($0, original.strip) }.count
        guard surviving <= 1, surviving == 0 || original.currentIndex(runtime: runtime) != nil else {
            return uncertain("Fresh creation lost unique original source custody.")
        }
        // The final peer check requires the source in its old physical slot.
        // Use that slot only to aim the Mixer challenge after a redraw.
        guard census.count == population.count,
              let index = population.firstIndex(where: { CFEqual($0, original.strip) }) else {
            return uncertain("Fresh creation lost its physical source census.")
        }
        let hint = AXMixerStripBinding.Binding(window: original.window, mixer: original.mixer,
            strip: surviving == 1 ? original.strip : census[index], document: original.document)
        let renewal = await renewSourceThroughOriginalHeader(pair, original: original, runtime: runtime,
            selectedHeaderRequired: false, sourceDisposition: surviving == 0 ? .retiredOriginal : .survivingOriginal,
            restoringMixerGeometry: mixerBefore, observingPeerHeaders: [], prioritizingMixerStrip: hint,
            recoveringRetiredFocusFrom: surviving == 0 ? focusBaseline?.stillFocused(runtime: runtime) : nil)
        extras["ui_effects"] = uiEffects(of: renewal.effects, mixerBefore: mixerBefore)
        guard let source = renewal.source, source.permits(runtime: runtime) else {
            return uncertain("Fresh creation failed exact original-header source renewal or restoration.")
        }
        func occupied() -> (AXLogicProElements.AssignedSendMenuControl, [SendSlotObservation])? {
            var controls: [AXLogicProElements.AssignedSendMenuControl] = []
            guard let slots = AXLogicProElements.sendSlotObservations(in: source.pair.strip.strip,
                runtime: runtime.ax, observingAssignedGroup: { controls.append($0) }), controls.count == 1,
                  let slot = singletonSend(in: slots),
                  slot.ordinal == controls[0].ordinal, slot.bypassed != nil, slot.levelRaw?.isFinite == true,
                  let knob = controls[0].level else { return nil }
            let raw: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(knob,
                kAXValueAttribute as String, runtime: runtime.ax)
            guard case .success(.some(let value)) = raw, CFGetTypeID(value) == CFNumberGetTypeID(),
                  let number = value as? NSNumber, number.doubleValue.isFinite,
                  number.doubleValue == slot.levelRaw else { return nil }
            return (controls[0], slots)
        }
        let expectedPopulation = population.map { CFEqual($0, original.strip) ? source.pair.strip.strip : $0 }
        func populationAndPeersHeld() -> Bool {
            guard let current = removalCensus(original, runtime: runtime), current.count == expectedPopulation.count,
                  zip(current, expectedPopulation).allSatisfy({ CFEqual($0, $1) }) else { return false }
            for index in current.indices where !CFEqual(current[index], source.pair.strip.strip) {
                guard let slots = AXLogicProElements.sendSlotObservations(in: current[index], runtime: runtime.ax) else { return false }
                if slots == peerSlots[index] { continue }
                // Native first-assignment padding: one previously empty Send
                // row may become two empty rows. No occupied/protected value or
                // arbitrary count change is accepted by this specific case.
                guard peerSlots[index] == [.init(ordinal: 0, state: .observedEmpty)],
                      slots == [.init(ordinal: 0, state: .observedEmpty), .init(ordinal: 1, state: .observedEmpty)] else { return false }
            }
            return source.permits(runtime: runtime)
        }
        guard let (control, slots) = occupied(), populationAndPeersHeld() else {
            return uncertain("Fresh occupied control, complete physical population or protected peer Sends were not observed.")
        }
        let after = await AXMixerStripBinding.$current.withValue(source.pair.strip) {
            await getOutputObservation(runtime: runtime, sendOrdinal: control.ordinal, timing: timing,
                observingSendMode: sendCreationObserver != nil, readingOriginalScope: source.observation)
        }
        guard after.assignment == .stereoOutput, let checks = after.sendNonRoutingChecks, !checks.isEmpty,
              populationAndPeersHeld(),
              let (final, finalSlots) = occupied(), control.ordinal == final.ordinal, slots == finalSlots,
              source.permits(runtime: runtime) else {
            return uncertain("Fresh creation lost its independent checked Stereo destination or native protected after-state.")
        }
        extras["after"] = OutputAssignment.stereoOutput.json; extras["changed"] = true
        extras["send_ordinal_after"] = final.ordinal
        if let slot = finalSlots.first(where: { $0.ordinal == final.ordinal }) {
            extras["level_db"] = slot.levelDB
            extras["level_raw"] = slot.levelRaw; extras["level_description"] = slot.levelDescription
            extras["bypassed"] = slot.bypassed
        }
        extras["protected_nonrouting_titles"] = checks; extras["strip_count_after"] = expectedPopulation.count
        extras["source_renewal"] = source.pair.source; extras["reference_reread_required"] = true
        extras["source_index_after"] = source.index; extras["verify_source"] = "ax_send_menu_checkmark"
        extras["snapshot_atomic"] = false
        guard formats?.matches(source.pair.strip.strip, runtime: runtime.ax, extras: &extras) != false else {
            return uncertain("The renewed Send source format could not be verified. Stop dependent writes.")
        }
        if let observer = sendCreationObserver {
            guard let mode = after.sendMode else {
                return uncertain("Fresh creation has no complete native default-mode evidence for compensation.")
            }
            let peerReads = expectedPopulation.map { AXLogicProElements.sendSlotObservations(in: $0, runtime: runtime.ax) }
            guard peerReads.allSatisfy({ $0 != nil }) else {
                return uncertain("Fresh creation lost its complete native peer Send after-state.")
            }
            let proof = CreatedSendObservation(source: source, control: final, footprint: finalSlots,
                nonRoutingChecks: checks, mode: mode, population: expectedPopulation,
                beforePeers: peerSlots, afterPeers: peerReads.compactMap { $0 })
            guard proof.permits(runtime: runtime) else {
                return uncertain("Fresh creation lost native control, mode, level, bypass or peer custody before publication.")
            }
            observer(proof)
        }
        extras["inverse"] = RoutingInverse(command: "set_send_output_verified", owner: source.pair.strip,
            before: nil, after: .stereoOutput, control: final.list, sendOrdinal: final.ordinal,
            inverseState: .init(footprint: finalSlots, nonRoutingChecks: checks), runtime: runtime.ax).issue()
        return .init(result: .success(HonestContract.encodeStateA(extras: extras)), assignment: .stereoOutput,
            sendNonRoutingChecks: checks)
    }

    static func finishSendRestoration(_ removed: RemovedSendObservation, original: AXMixerStripBinding.Binding,
        mixerBefore: HeldSelectionAssociation.MixerViewportGeometry?,
        focusBaseline: HeldSelectionAssociation.OriginalHeaderFocusBaseline? = nil, formats: RouteFormats?,
        population: [AXUIElement], extras initial: [String: Any], runtime: AXLogicProElements.Runtime,
        timing: OutputAssignmentTiming?) async -> CheckedOutputReading {
        var extras = initial
        func uncertain(_ hint: String) -> CheckedOutputReading {
            extras["hint"] = hint
            return .init(result: .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)), assignment: nil)
        }
        // Only this native capsule's current source/header, never a caller's
        // ordinal or destination label, supplies renewal after its one inverse leaf.
        guard removed.source.pair.strip.matches(original),
              let census = removalCensus(original, runtime: runtime),
              !census.contains(where: { CFEqual($0, original.strip) }) else {
            return uncertain("Explicit inverse has no observed original-source retirement and native renewal authority.")
        }
        let renewal = await renewSourceThroughOriginalHeader(removed.source.pair, original: original,
            runtime: runtime, selectedHeaderRequired: false, restoringMixerGeometry: mixerBefore, observingPeerHeaders: [],
            recoveringRetiredFocusFrom: focusBaseline?.stillFocused(runtime: runtime))
        extras["ui_effects"] = uiEffects(of: renewal.effects, mixerBefore: mixerBefore)
        guard let source = renewal.source, source.permits(runtime: runtime) else {
            return uncertain("Explicit inverse failed its exact original-header renewal or restoration.")
        }
        func restoredControl() -> AXLogicProElements.AssignedSendMenuControl? {
            var controls: [AXLogicProElements.AssignedSendMenuControl] = []
            guard let slots = AXLogicProElements.sendSlotObservations(in: source.pair.strip.strip, runtime: runtime.ax,
                observingAssignedGroup: { controls.append($0) }), controls.count == 1,
                  let occupied = singletonSend(in: slots), occupied.ordinal == controls[0].ordinal,
                  occupied.levelRaw == removed.before.levelRaw, occupied.bypassed == removed.before.bypassed else { return nil }
            return controls.first
        }
        guard let control = restoredControl(), source.permits(runtime: runtime) else {
            return uncertain("Restored occupancy or protected level/bypass was not independently observed; no further inverse was attempted.")
        }
        let after = await AXMixerStripBinding.$current.withValue(source.pair.strip) {
            await getOutputObservation(runtime: runtime, sendOrdinal: control.ordinal, timing: timing,
                readingOriginalScope: source.observation)
        }
        if let data = after.result.message.data(using: .utf8), let receipt = try? JSONSerialization.jsonObject(with: data) {
            extras["after_acquisition"] = receipt
        }
        let expectedPopulation = population.map { CFEqual($0, original.strip) ? source.pair.strip.strip : $0 }
        guard after.assignment == removed.checkedDestination, after.sendNonRoutingChecks == removed.nonRoutingChecks,
              let final = restoredControl(), control.matches(final),
              let finalPopulation = removalCensus(original, runtime: runtime), finalPopulation.count == expectedPopulation.count,
              zip(finalPopulation, expectedPopulation).allSatisfy({ CFEqual($0, $1) }), source.permits(runtime: runtime) else {
            return uncertain("The explicit inverse lost its checked destination, raw mode/protected state, control or complete population.")
        }
        extras["after"] = removed.checkedDestination.json
        extras["changed"] = true; extras["strip_count_after"] = finalPopulation.count
        extras["source_renewal"] = source.pair.source; extras["reference_reread_required"] = true
        extras["source_index_after"] = source.index; extras["verify_source"] = "ax_send_menu_checkmark"
        extras["snapshot_atomic"] = false
        guard formats?.matches(source.pair.strip.strip, runtime: runtime.ax, extras: &extras) != false else {
            return uncertain("The renewed Send source format could not be verified. Stop dependent writes.")
        }
        return .init(result: .success(HonestContract.encodeStateA(extras: extras)), assignment: after.assignment,
            sendNonRoutingChecks: after.sendNonRoutingChecks,
            restoredSend: .init(source: source, control: final, population: finalPopulation))
    }
}
