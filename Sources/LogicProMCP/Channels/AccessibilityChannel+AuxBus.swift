@preconcurrency import ApplicationServices
import Foundation

/// What `ensure_aux_bus_verified` made, so that it can be taken away again as long as nobody changed it (#967).
/// Kept in this server only: a restart forgets it, and then nothing is removed.
final class AuxBusReceipts: @unchecked Sendable {
    struct Receipt: Sendable {
        let id: String
        let document: String
        let bus: Int
        let via: AuxBus.Via
        /// The source strip as it read when everything was done, and its output before.
        let source: AuxBus.Strip
        let outputBefore: OutputAssignment?
        /// The Aux as it read when everything was done; nil when an existing one was used.
        let created: AuxFace?
    }

    static let shared = AuxBusReceipts()
    private let lock = NSLock()
    private var kept: [Receipt] = []

    func keep(_ receipt: Receipt) { lock.withLock { kept.append(receipt); if kept.count > 64 { kept.removeFirst() } } }
    func find(_ id: String) -> Receipt? { lock.withLock { kept.first { $0.id == id } } }
    func forget(_ id: String) { lock.withLock { kept.removeAll { $0.id == id } } }
}

/// Everything on an Aux strip that a user can set there: its routing, and each control with its value.
struct AuxFace: Equatable, Sendable {
    let routing: AuxBus.Strip
    let controls: [String]

    /// What differs, in words for the caller.
    func changes(to now: AuxFace) -> [String] {
        var changed: [String] = []
        if routing.name != now.routing.name { changed.append("name") }
        if routing.input != now.routing.input { changed.append("input") }
        if routing.output != now.routing.output { changed.append("output") }
        if routing.sends != now.routing.sends || routing.knobs != now.routing.knobs { changed.append("sends") }
        if controls != now.controls { changed.append(contentsOf: Set(controls).symmetricDifference(now.controls).sorted()) }
        return changed
    }
}

extension AccessibilityChannel {
    /// Reads the strip's own sliders, switches and plug-in slots. Meters are left out: they move by themselves.
    static func auxFace(of strip: AXUIElement, runtime: AXHelpers.Runtime) -> AuxFace? {
        guard let children = AXLogicProElements.childrenIfRead(strip, runtime: runtime),
              let slots = AXLogicProElements.audioPluginInsertSlots(in: strip, runtime: runtime) else { return nil }
        var controls = slots.filter { !$0.isEmpty }.map { "plug-in \($0.name ?? "?")" + ($0.isBypassed == true ? " bypassed" : "") }
        for child in children {
            guard let role = AXHelpers.getRole(child, runtime: runtime) else { return nil }
            guard [kAXSliderRole as String, kAXCheckBoxRole as String, kAXButtonRole as String].contains(role) else { continue }
            let label = AXHelpers.getDescription(child, runtime: runtime) ?? ""
            if auxMeters.contains(where: { $0.containsNormalized(label) }) { continue }
            let value: AnyObject? = AXHelpers.getAttribute(child, kAXValueAttribute as String, runtime: runtime)
            controls.append(label + (value.map { " \($0)" } ?? ""))
        }
        return AuxFace(routing: routing(of: strip, runtime: runtime), controls: controls)
    }

    private static let auxMeters = [AXLocalePolicy.mixerGainReductionMeterControl, AXLocalePolicy.mixerPeakLevelMeter]

    static func auxStopped(_ runtime: AXLogicProElements.Runtime) -> Bool {
        AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportPlayControl, runtime: runtime) == false
            && AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportRecordControl, runtime: runtime) == false
    }

    static func document(of window: AXUIElement, runtime: AXLogicProElements.Runtime) -> String? {
        guard case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) else { return nil }
        return document
    }

    /// `ensure_aux_bus_verified` (#967): the return of a track, used when it is there and made when it is not. The track's
    /// send or output goes to a bus; for a bus no strip reads, Logic itself makes the Aux. A second call finds the connection and writes nothing.
    static func ensureAuxBus(
        params: [String: String], runtime: AXLogicProElements.Runtime = .production,
        timing: MixerPopupTiming = .live, receipts: AuxBusReceipts = .shared
    ) async -> ChannelResult {
        let operation = "mixer.ensure_aux_bus_verified", ax = runtime.ax
        var extras: [String: Any] = ["operation": operation, "write_attempted": false]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras.merging(more) { $1 }))
        }
        func unsure(_ reason: HonestContract.UncertainReason, _ hint: String) -> ChannelResult {
            extras["hint"] = hint
            return .success(HonestContract.encodeStateB(reason: reason, extras: extras))
        }
        let track = params["track"].flatMap(Int.init)
        guard AXMixerStripBinding.current != nil || (track ?? -1) >= 0,
              let via = AuxBus.Via(rawValue: params["via"] ?? "send") else {
            return refuse(.invalidParams, "ensure_aux_bus_verified needs 'track' or 'target_ref', and 'via' as send or output.")
        }
        let asked = params["bus"].flatMap(Int.init), wantedName = params["name"]
        let level = params["level_db"].flatMap(level)
        extras["via"] = via.rawValue
        if let level, let refusal = levelBetweenSteps(level, on: .send, extras: extras) { return refusal }
        guard auxStopped(runtime) else {
            return refuse(.unsupportedState, "Logic is playing or recording, or its transport did not read. Nothing was changed.")
        }

        let whole: WholeMixer
        switch await WholeMixer.show(runtime: runtime, timing: timing) {
        case .success(let shown): whole = shown
        case .failure(.noMixer): return refuse(.elementNotFound, "The Mixer is not visible or did not read. Show it with logic_navigate toggle_view. Nothing was changed.")
        case .failure(.view(let why)): return refuse(.elementNotFound, "All strips have to be in view to tell which busses are in use, and \(why). Nothing was changed.")
        }
        defer { whole.restore(runtime: ax) }
        var unproved = ""
        guard let project = document(of: whole.window, runtime: runtime),
              let elements = whole.strips(runtime: ax), let before = whole.routing(runtime: ax), elements.count == before.count,
              let (source, strip) = AXPluginTrackBinding.requestedStrip(
                track: track ?? -1, mixer: whole.mixer, runtime: runtime, onRefusal: { unproved = $0 }),
              before.indices.contains(source) else {
            return refuse(.elementNotFound, AXPluginTrackBinding.unprovedStripHint, ["strip_unproved_reason": unproved])
        }
        extras["mixer_strip_index"] = source

        // Which bus: the one asked for, or the one the return of that name reads, or a free one.
        var bus = asked
        if bus == nil, let wantedName {
            let named = before.indices.filter { before[$0].name == wantedName && before[$0].inputBus != nil }
            guard named.count <= 1 else {
                return refuse(.ambiguousTargetName, "\(named.count) strips named '\(wantedName)' read a bus. Say which one with 'bus'. Nothing was changed.",
                              ["buses": named.compactMap { before[$0].inputBus }])
            }
            bus = named.first.flatMap { before[$0].inputBus }
        }
        if let bus, before[source].feeds(bus) {
            let receivers = AuxBus.receivers(of: bus, in: before)
            let linked = via == .output ? before[source].outputBus == bus : before[source].sendBuses.contains(bus)
            if linked, !receivers.isEmpty {
                extras.merge(["bus": bus, "changed": false, "reused": true, "created_aux": NSNull(),
                              "receivers": receivers.map { ["strip_index": $0, "name": before[$0].name as Any] }]) { $1 }
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            if linked {
                return refuse(.busHasNoReceiver, "The track already goes to bus \(bus), but no strip reads that bus. Take another bus. Nothing was changed.", ["bus": bus])
            }
        }
        if bus == nil {
            let unknown = before.indices.filter { !before[$0].unknown.isEmpty }
            guard unknown.isEmpty else {
                return refuse(.routingDependencyUnknown, "Some strips do not say which bus they use, so no bus can be called free. Say which one to use with 'bus'. Nothing was changed.",
                              ["strips": unknown.map { ["strip_index": $0, "name": before[$0].name as Any, "unread": before[$0].unknown] }])
            }
        }

        // The slot menu shows which busses Logic itself gives a strip's name to, so the free one is chosen with it open.
        let slot: AXUIElement?
        switch via {
        case .output: slot = AXLogicProElements.outputSlotButton(in: strip, runtime: ax)
        case .send:
            var empty: [AXUIElement] = []
            _ = AXLogicProElements.sendSlotObservations(in: strip, runtime: ax, observingEmptySlot: { empty.append($0.control) })
            slot = empty.first
        }
        guard let slot else {
            return refuse(.elementNotFound, via == .send ? "This strip has no empty send slot. Nothing was changed." : "This strip has no output slot. Nothing was changed.")
        }
        guard let popup = await MixerPopup.open(slot, in: [whole.mixer], timing: timing, runtime: ax) else {
            return refuse(.elementNotFound, "The slot opened no menu. Nothing was changed.")
        }
        func leave(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) async -> ChannelResult {
            let closed = await popup.close(timing: timing, runtime: ax)
            return refuse(error, hint + " Nothing was changed.", more.merging(["menu_closed": closed]) { $1 })
        }
        guard let offered = busMenuEntries(in: popup.menu, runtime: ax), !offered.isEmpty else {
            return await leave(.readbackUnavailable, "The slot's menu did not read whole.")
        }
        if bus == nil { bus = AuxBus.free(in: before, offered: offered) }
        guard let bus else { return await leave(.unsupportedState, "Every bus is in use.") }
        extras["bus"] = bus
        let receivers = AuxBus.receivers(of: bus, in: before)
        extras["reused"] = !receivers.isEmpty
        extras["receivers"] = receivers.map { ["strip_index": $0, "name": before[$0].name as Any] }
        if case .refused(let error, let hint, let more) = busCheck(into: bus, from: source, strips: elements, runtime: ax, creatingAux: true) {
            return await leave(error, hint + ".", more)
        }
        guard case .item(let item, let path) = outputMenuChoice(for: .bus(bus), in: popup.menu, runtime: ax),
              AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: ax) as Bool? == true else {
            return await leave(.elementNotFound, "The menu does not offer bus \(bus) exactly once.")
        }
        let knobsBefore = sendKnobs(of: strip, runtime: ax).map(\.level)
        guard whole.routing(runtime: ax) == before, auxStopped(runtime), document(of: whole.window, runtime: runtime) == project, !Task.isCancelled else {
            return await leave(.staleSnapshot, "The Mixer changed while the menu was open.")
        }
        extras["write_attempted"] = true
        extras["menu_path"] = path
        _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: ax)
        extras["menu_closed"] = await popup.close(chosen: true, timing: timing, runtime: ax)

        // Two equal readings: Logic rebuilds the strips when it makes one.
        var last: [AuxBus.Strip]?
        let landed = await poll(timing.landing, every: timing.poll) { () -> AuxBus.Landed? in
            let now = whole.routing(runtime: ax)
            defer { last = now }
            guard let now, now == last else { return nil }
            return AuxBus.landed(before: before, now: now, source: source, via: via, bus: bus, mayCreate: receivers.isEmpty)
        }
        guard let landed, landed.created != nil || !receivers.isEmpty, let after = last else {
            extras["strip_count_before"] = before.count
            extras["strip_count_after"] = last?.count ?? NSNull()
            return unsure(.readbackMismatch, "Bus \(bus) was chosen, but the Mixer does not show just that change. Look at it before the next write; nothing was put back.")
        }
        extras["changed"] = true
        extras["source_strip_index"] = landed.source
        func stripAt(_ index: Int) -> AXUIElement? { whole.strips(runtime: ax).flatMap { $0.count == after.count ? $0[index] : nil } }

        var missed: [String] = []
        if let level, via == .send {
            if let source = stripAt(landed.source), let knob = newSendKnob(in: source, before: knobsBefore, runtime: ax),
               case .reached(let reading) = stepSlider(knob, runtime: ax, isCurrent: { !Task.isCancelled },
                                                       distance: { levelDistance(from: $0.text, to: level) }) {
                extras["send_level_db"] = reading.text ?? NSNull()
            } else { missed.append("level_db") }
        }
        if let created = landed.created {
            if let wantedName {
                if let aux = stripAt(created), await renameStrip(aux, at: created, to: wantedName, in: whole, timing: timing, runtime: runtime) {} else { missed.append("name") }
            }
            if let token = params["output"], let output = OutputAssignment(token: token) {
                if let aux = stripAt(created), await chooseOutput(output, of: aux, at: created, in: whole, timing: timing, runtime: ax) {} else { missed.append("output") }
            }
        }
        guard let final = whole.routing(runtime: ax), final.count == after.count,
              final.indices.allSatisfy({ $0 == landed.source || $0 == landed.created || final[$0] == after[$0] }) else {
            return unsure(.readbackUnavailable, "The connection stands, but the Mixer did not read whole afterwards. Read it again; it cannot be removed by receipt.")
        }
        let face = landed.created.flatMap(stripAt).flatMap { auxFace(of: $0, runtime: ax) }
        guard landed.created == nil || face != nil else {
            return unsure(.readbackUnavailable, "The connection stands, but the Mixer did not read whole afterwards. Read it again; it cannot be removed by receipt.")
        }
        let receipt = AuxBusReceipts.Receipt(
            id: "auxbus_" + UUID().uuidString, document: project, bus: bus, via: via, source: final[landed.source],
            outputBefore: via == .output ? before[source].outputAssignment : nil, created: face)
        receipts.keep(receipt)
        extras["receipt"] = receipt.id
        extras["inverse"] = ["tool": "logic_mixer", "command": "remove_aux_bus_verified", "params": ["receipt": receipt.id, "confirmed": true] as [String: Any]]
        extras["created_aux"] = landed.created.map { index -> Any in
            ["strip_index": index, "name": final[index].name as Any, "bus": bus, "output": final[index].outputAssignment?.json as Any]
        } ?? NSNull()
        guard missed.isEmpty else {
            extras["not_done"] = missed
            return unsure(.readbackMismatch, "The connection stands, but this did not take: " + missed.joined(separator: ", ") + ".")
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }

    /// The send knobs of a strip in the order it shows them, with their raw levels.
    private static func sendKnobs(of strip: AXUIElement, runtime: AXHelpers.Runtime) -> [(knob: AXUIElement, level: Double?)] {
        AXHelpers.getChildren(strip, runtime: runtime).filter {
            AXHelpers.getRole($0, runtime: runtime) == kAXSliderRole as String
                && (AXHelpers.getAttribute($0, kAXHelpAttribute as String, runtime: runtime) as String?).map {
                    AXLocalePolicy.sendLevelKnobHelpKeyword.containsAny(in: $0) } == true
        }.map { ($0, AXValueExtractors.extractSliderValue($0, runtime: runtime)) }
    }

    /// The knob a new send brought. With several sends Logic shows the knobs apart from the sends, so it is the one
    /// whose removal leaves the levels of before. Nil when two places fit: two silent sends beside each other.
    private static func newSendKnob(in strip: AXUIElement, before: [Double?], runtime: AXHelpers.Runtime) -> AXUIElement? {
        let now = sendKnobs(of: strip, runtime: runtime)
        guard !before.contains(where: { $0 == nil }), now.count == before.count + 1 else { return nil }
        let fits = now.indices.filter { index in
            var rest = now.map(\.level)
            rest.remove(at: index)
            return rest == before
        }
        return fits.count == 1 ? now[fits[0]].knob : nil
    }

    /// One strip's output through its own slot menu, read again from the strip.
    private static func chooseOutput(_ output: OutputAssignment, of strip: AXUIElement, at index: Int, in whole: WholeMixer,
                                     timing: MixerPopupTiming, runtime: AXHelpers.Runtime) async -> Bool {
        func reads() -> Bool {
            guard let strips = whole.strips(runtime: runtime), strips.indices.contains(index) else { return false }
            return routing(of: strips[index], runtime: runtime).outputAssignment == output
        }
        if reads() { return true }
        if case .bus(let bus) = output {
            guard let strips = whole.strips(runtime: runtime),
                  case .receivers = busCheck(into: bus, from: index, strips: strips, runtime: runtime) else { return false }
        }
        guard let slot = AXLogicProElements.outputSlotButton(in: strip, runtime: runtime),
              let popup = await MixerPopup.open(slot, in: [whole.mixer], timing: timing, runtime: runtime) else { return false }
        guard case .item(let item, _) = outputMenuChoice(for: output, in: popup.menu, runtime: runtime) else {
            _ = await popup.close(timing: timing, runtime: runtime)
            return false
        }
        _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime)
        _ = await popup.close(chosen: true, timing: timing, runtime: runtime)
        return await poll(timing.landing, every: timing.poll) { reads() ? true : nil } == true
    }
}
