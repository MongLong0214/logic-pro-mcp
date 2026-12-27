@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    static func sideChainScanDeadline(_ deadline: ContinuousClock.Instant) -> ContinuousClock.Instant {
        // Leave two landing intervals for unlink, deletion and their readbacks.
        deadline - .seconds(2 * MixerPopupTiming.live.landing)
    }

    // An unread insert is neither a consumer nor proof of absence. Scan past
    // it so a later checked bus still protects the connection.
    static func sideChainConsumers(_ bus: Int, in drawing: AuxBus.Drawing, whole: WholeMixer,
                                   document: String, runtime: AXLogicProElements.Runtime,
                                   timing: MixerPopupTiming) async -> (consumer: String?, unread: [String], uninspected: Bool, stock: Int) {
        var unread: [String] = []
        var uninspected = false
        var stock = 0
        let end = sideChainScanDeadline(OperationTraceContext.current?.deadline ?? ContinuousClock.now + .seconds(90))
        func stopped() -> String? {
            if !OperationTraceContext.canPrepareMenu { return "interrupted" }
            return ContinuousClock.now >= end ? "budget exhausted" : nil
        }
        for (index, element) in drawing.elements.enumerated() {
            if !OperationTraceContext.canPrepareMenu {
                return (nil, unread + ["strip \(index) onward uninspected: interrupted"], true, stock)
            }
            guard let slots = AXLogicProElements.audioPluginInsertSlots(in: element, runtime: runtime.ax) else {
                uninspected = true
                unread.append("strip \(index) insert slots unavailable")
                continue
            }
            for slot in slots where slot.occupied {
                let location = "strip \(index) slot \(slot.index)"
                guard let plugin = slot.name else {
                    uninspected = true
                    unread.append(location + " plug-in name unavailable")
                    continue
                }
                let label = location + " " + plugin
                // These stock editors have no Side Chain selector. A display
                // name alone cannot certify absence, so disclose the skip.
                if ["Gain", "Channel EQ", "ChromaVerb"].contains(plugin) {
                    stock += 1
                    unread.append(label + " not inspected (no stock Side Chain selector)")
                    continue
                }
                if let reason = stopped() {
                    return (nil, unread + [label + " onward uninspected: " + reason], true, stock)
                }
                let owner = AXMixerStripBinding.Binding(window: whole.window, mixer: whole.mixer,
                    strip: element, document: document)
                let result = await AXMixerStripBinding.$current.withValue(owner) {
                    await sideChain(params: ["slot": String(slot.index), "plugin_name": plugin],
                        writing: false, runtime: runtime, timing: timing, scanDeadline: end)
                }
                let body = SagaWire.jsonObject(result.message) as? [String: Any]
                guard result.isSuccess, body?["state"] as? String == "A",
                      let source = body?["source"] as? [String: Any], let kind = source["kind"] as? String else {
                    // An inspected editor with no visible selector is an ancillary
                    // unread. A skipped or interrupted inspection cannot clear a feeder.
                    if stopped() != nil || body?["error"] as? String != HonestContract.FailureError.paramControlNotFound.rawValue {
                        uninspected = true
                    }
                    unread.append(label + " " + (body?["error"] as? String ?? "source unavailable"))
                    continue
                }
                if kind == "bus", source["number"] as? Int == bus { return (label, unread, uninspected, stock) }
                if let reasons = body?["dependency_reasons"] as? [String] {
                    unread += reasons.map { label + " " + $0 }
                }
                if !["none", "input"].contains(kind) && !(kind == "bus" && source["number"] is Int) {
                    unread.append(label + " bus dependency unresolved")
                }
                if body?["mixer_view_restored"] as? Bool != true || body?["window_closed"] as? Bool == false {
                    unread.append(label + " editor or Mixer restoration unverified")
                }
            }
        }
        return (nil, unread, uninspected, stock)
    }

    /// `remove_aux_bus_verified` (#967): takes back what one `ensure_aux_bus_verified` made, the connection first and then
    /// the Aux. Anything the user changed on either since, or another strip that uses the bus, and nothing is touched.
    static func removeAuxBus(
        params: [String: String], runtime: AXLogicProElements.Runtime = .production,
        timing: MixerPopupTiming = .live, compensatingRepair: Bool = false
    ) async -> ChannelResult {
        OperationTraceContext.current?.reserveMenuCleanup?()
        let ax = runtime.ax
        var extras: [String: Any] = ["operation": "mixer.remove_aux_bus_verified", "write_attempted": false]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras.merging(more) { $1 }))
        }
        guard let id = params["receipt"], let execution = AuxBus.execution, execution.key == "remove_" + id,
              let journal = execution.journal, let claim = execution.claim,
              case .completed(let outcome)? = await journal.record(for: id),
              let receipt = outcome.auxReceipt, receipt.id == id, receipt.session == execution.session else {
            return refuse(.staleSnapshot, "No retained creation outcome in this session. Inspect the Mixer. Nothing was removed.")
        }
        if compensatingRepair { extras["repair_compensation"] = true }
        extras["idempotency_key"] = execution.key
        extras.merge(["receipt": id, "bus": receipt.bus, "via": receipt.via.rawValue]) { $1 }
        guard auxStopped(runtime) else {
            return refuse(.unsupportedState, "Logic is playing or recording, or its transport did not read. Nothing was removed.")
        }
        return await WholeMixer.withView(runtime: runtime, timing: timing, refusing: { hint, restored in
            refuse(.elementNotFound, hint, ["mixer_view_restored": restored])
        }, body: takeBack)

        func takeBack(_ whole: WholeMixer) async -> ChannelResult {
            guard CFEqual(whole.window, receipt.window), document(of: whole.window, runtime: runtime) == receipt.document else {
                return refuse(.projectIdentityMismatch, "Another project is in front than the one this was made in. Nothing was removed.")
            }
            func changed(_ fields: [String], at index: Int? = nil) -> ChannelResult {
                var more: [String: Any] = ["left": "everything", "changed_since": fields]
                var whereChanged = "The project or its strips"
                if let index {
                    more["strip_index"] = index
                    whereChanged = "Strip \(index) '\(receipt.drawing.routes[index].name ?? "?")'"
                }
                return refuse(.staleSnapshot, whereChanged + " changed or could not be verified (" +
                              fields.joined(separator: ", ") + "). Nothing was removed.", more)
            }

            let expected = receipt.drawing.routes
            func differences(_ routes: [AuxBus.Strip]) -> ChannelResult? {
                guard routes.count == expected.count else { return changed(["strip_count"]) }
                guard AuxBus.uniformRows(routes) else { return changed(["send_row_count"]) }
                for i in routes.indices where expected[i] != routes[i] {
                    return changed(expected[i].changes(to: routes[i]), at: i)
                }
                return nil
            }
            var peers = await exposeRedrawnAuxPeers(whole, expected: expected, source: receipt.sourceIndex, bus: receipt.bus,
                extras: &extras, runtime: runtime, timing: timing, current: current)
            guard let start = auxDrawing(whole, runtime: ax, peers: peers) else {
                if let live = whole.strips(runtime: ax),
                   let failure = differences(live.map({ routing(of: $0, runtime: ax) })) { return failure }
                return changed(["strip_enumeration_or_uniqueness"])
            }

            let before = start.routes, elements = start.elements
            let outputEdge = elements.last.flatMap { AXLogicProElements.elementFrame($0, runtime: ax) }?.maxX
            if let failure = differences(before) { return failure }
            guard start.follows(receipt.drawing) else { return changed(["identity"]) }
            // auxDrawing rules out duplicate routes. The live source at this
            // position is the only match, with ordinals from this drawing.
            let source = receipt.sourceIndex
            var aux: Int?
            if let created = receipt.created {
                guard whole.canRestoreSelection else {
                    return refuse(.readbackUnavailable, "The Mixer selection did not read. Nothing was removed.")
                }
                let readers = AuxBus.receivers(of: receipt.bus, in: before)
                guard readers.count == 1, readers[0] == receipt.auxIndex else {
                    return refuse(.staleSnapshot, "Bus \(receipt.bus) is no longer read by just the Aux that was made. What was made stays.",
                                  ["left": "everything", "receivers": readers])
                }
                guard start.retainsReceiver(receipt.drawing, at: readers[0]) else {
                    return changed(["aux_identity"], at: readers[0])
                }
                guard let face = auxFace(of: elements[readers[0]], runtime: runtime) else {
                    return changed(["aux_controls_or_plugin_slots"], at: readers[0])
                }
                guard face.routing == created.routing, face.controls == created.controls,
                      created.matchesSettings(face, strict: compensatingRepair, extras: &extras) else { return changed(created.changes(to: face), at: readers[0]) }
                // A receipt can support comparison, never absence of a live feeder.
                let unread = before.indices.filter { $0 != source && (peers.unread.contains($0) || !before[$0].unknown.isEmpty) }
                let others = before.indices.filter { $0 != source && before[$0].feeds(receipt.bus) }
                guard others.isEmpty, unread.isEmpty else {
                    return refuse(.staleSnapshot, others.isEmpty ? "Some strips do not say which bus they feed. What was made stays."
                        : "Other strips send to bus \(receipt.bus) by now. What was made stays.",
                                  ["left": "everything", "strips": others.isEmpty ? unread : others])
                }
                // A track of the Aux can carry automation that the Mixer does not show.
                guard let tracks = AXLogicProElements.trackNames(runtime: runtime) else {
                    return refuse(.readbackUnavailable, "The track headers did not read, so a track of the Aux cannot be ruled out. What was made stays.", ["left": "everything"])
                }
                guard tracks == receipt.tracks else { return changed(["track_names"]) }
                guard !tracks.values.contains(where: { $0 == face.routing.name }) else {
                    return refuse(.staleSnapshot, "A track has the name of the Aux and can hold automation. What was made stays.",
                                  ["left": "everything", "changed_since": ["aux_track"]])
                }
                let scan = await sideChainConsumers(receipt.bus, in: start, whole: whole,
                    document: receipt.document, runtime: runtime, timing: timing)
                if !scan.unread.isEmpty { extras["side_chain_unread"] = scan.unread }
                if let consumer = scan.consumer {
                    extras["side_chain_consumer"] = consumer
                    return changed(["side_chain_consumer"])
                }
                if scan.uninspected || (compensatingRepair && !approvedBusHasNoSideChainConsumer(scan)) {
                    return changed(["side_chain_unread"])
                }
                aux = readers[0]
            }

            func ownershipFailure(excluding popup: MixerPopup? = nil) -> String? {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return "session" }
                // The restoration and Delete menus are transient descendants
                // of this project, just like the connection menu during ensure.
                let stopped = popup.map { auxStopped(in: whole.window, excluding: $0, runtime: runtime) }
                    ?? auxStopped(runtime)
                guard stopped else { return "transport" }
                guard document(of: whole.window, runtime: runtime) == receipt.document else { return "document" }
                guard !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked else { return "dialog" }
                guard AXLogicProElements.trackNames(runtime: runtime) == receipt.tracks else { return "track_names" }
                guard AXLogicProElements.allTrackHeaders(runtime: runtime).elementsEqual(receipt.headers, by: { CFEqual($0, $1) })
                else { return "header_identity" }
                return nil
            }
            func current() -> Bool { ownershipFailure() == nil }
            func drawingFailure(_ drawing: AuxBus.Drawing, excluding popup: MixerPopup? = nil) -> String? {
                if let failure = ownershipFailure(excluding: popup) { return failure }
                guard peers.routingIn(whole, ax) == drawing.routes else { return "routes" }
                guard drawing.held(in: whole, runtime: ax) else { return "identity" }
                guard let aux else { return nil }
                guard peers.unread.isEmpty else { return "routes" }
                guard drawing.retainsReceiver(receipt.drawing, at: aux) else { return "aux_identity" }
                guard let face = auxFace(of: drawing.elements[aux], runtime: runtime),
                      let created = receipt.created else { return "aux_controls_or_plugin_slots" }
                guard face.routing == drawing.routes[aux] else { return "aux_routing" }
                guard face.controls == created.controls,
                      created.matchesSettings(face, strict: compensatingRepair, extras: &extras) else {
                    extras["aux_changes"] = created.changes(to: face)
                    return "aux_controls"
                }
                return drawing.held(in: whole, runtime: ax) ? nil : "identity"
            }
            if let failure = ownershipFailure() { return changed([failure]) }
            if receipt.via == .output, case .bus(let original)? = receipt.outputBefore,
               case .refused = busCheck(into: original, from: source, strips: elements, runtime: ax) {
                return refuse(.staleSnapshot, "Restoring the original bus is no longer safe. Nothing was removed.")
            }

            return await ControlSelection.protectAux(in: whole, drawing: start, source: source, deleting: aux,
                runtime: runtime, write: perform)

            func perform(_ alone: (AXUIElement, AXUIElement) -> Bool) async -> ChannelResult {
            // The connection.
            let slot = auxConnectionSlot(receipt.via, bus: receipt.bus, strip: elements[source], route: before[source], runtime: ax)
            guard let slot, let popup = await MixerPopup.open(slot, in: [whole.mixer], timing: timing, runtime: ax) else {
                return refuse(.elementNotFound, "The slot of the connection opened no menu. Nothing was removed.")
            }
            let choice: OutputMenuChoice = receipt.via == .send ? sendRemovalMenuChoice(in: popup.menu, runtime: ax)
                : receipt.outputBefore.map { outputMenuChoice(for: $0, in: popup.menu, runtime: ax, requiring: .output) } ?? .notOffered(offered: [])
            guard auxConnectionChecks(receipt.via, bus: receipt.bus, menu: popup.menu, runtime: ax) == receipt.sourceChecks else {
                extras["menu_closed"] = await popup.close(timing: timing, runtime: ax)
                return changed(["destination_or_mode_checks"], at: source)
            }
            // Record the failed check while the menu is still present. A
            // successful read after closing it cannot explain the refusal.
            let item: AXUIElement?
            if case .item(let leaf, _) = choice { item = leaf } else { item = nil }
            let restoreFailure: String?
            if item == nil { restoreFailure = "restoration_menu_choice" }
            else if !(await journal.owns(claim)) { restoreFailure = "journal_ownership" }
            else if let check = drawingFailure(start, excluding: popup) { restoreFailure = check }
            else if !alone(elements[source], whole.mixer) { restoreFailure = "source_selection" }
            else if !popup.isOpen(runtime: ax) { restoreFailure = "restoration_menu_closed" }
            else if let item, AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: ax) as Bool? == true {
                restoreFailure = nil
            } else { restoreFailure = "restoration_item_not_enabled" }
            guard let item, restoreFailure == nil else {
                let check = restoreFailure ?? "restoration_menu_choice"
                extras["restoration_check"] = check
                extras["menu_closed"] = await popup.close(timing: timing, runtime: ax)
                if let reason = ownershipFailure() { return changed([reason]) }
                if let live = peers.routingIn(whole, ax), let difference = differences(live) { return difference }
                if !start.held(in: whole, runtime: ax) { return changed(["identity"]) }
                return changed([check], at: source)
            }
            guard OperationTraceContext.admitMenuChoice() else {
                extras["menu_closed"] = await popup.close(timing: timing, runtime: ax)
                return refuse(OperationTraceContext.menuChoiceError, "Stopped before disconnecting the bus.")
            }
            _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: ax)
            extras["write_attempted"] = true
            extras["menu_closed"] = await popup.close(chosen: true, timing: timing, runtime: ax)
            // Keep the actual failed reads, including uneven padding. A later
            // census can lose the very difference that stopped the operation.
            var baseline = start
            var deleting: Int?
            var samples = 0
            var previous: [AuxBus.Strip]?
            var last: [AuxBus.Strip]?
            var live: [AXUIElement]?
            func sample() {
                samples += 1
                previous = last
                live = whole.strips(runtime: ax)
                last = peers.routes(live, ax)
            }
            func unsure(_ reason: HonestContract.UncertainReason, _ hint: String, _ failure: String) -> ChannelResult {
                if deleting == nil, extras["connection_removed"] as? Bool == true,
                   current() { sample() }
                let stable = last != nil && last == previous
                let expectedCount = before.count - (deleting == nil ? 0 : 1)
                let prior = before.indices.filter { !($0 == deleting && last?.count == expectedCount) }
                var replaced = Set<Int>()
                if let live, prior.count == live.count {
                    for i in live.indices where !CFEqual(live[i], baseline.elements[prior[i]]) { replaced.insert(i) }
                }
                extras["observed_changes"] = AuxBus.observedChanges(before: prior.map { baseline.routes[$0] },
                    now: last, source: prior.firstIndex(of: source) ?? -1, via: receipt.via, bus: receipt.bus,
                    replaced: replaced, restoring: receipt.original)
                extras["strip_count_before"] = before.count
                extras["strip_count_after"] = last?.count as Any? ?? NSNull()
                extras["landing_samples"] = samples
                extras["landing_stable"] = stable
                extras["landing_phase"] = deleting == nil ? "unlink" : "delete"
                var cause = failure
                if failure == "source_or_peer_mismatch" {
                    if last == nil { cause = "strip_enumeration" }
                    else if !stable { cause = "no_two_equal_reads" }
                    else if last?.count != expectedCount { cause = "strip_count" }
                    else if let last, !AuxBus.uniformRows(last) { cause = "send_row_count" }
                }
                extras["landing_failure"] = cause
                extras["hint"] = hint
                extras["safe_to_retry"] = false
                extras["left"] = "inspect_source_and_aux"
                return .success(HonestContract.encodeStateB(reason: reason, extras: extras))
            }
            peers = await exposeRedrawnAuxPeers(whole, expected: before, source: source, bus: receipt.bus,
                outputEdge: outputEdge, extras: &extras, runtime: runtime, timing: timing, current: current)
            let unlinked = await poll(timing.landing, every: timing.poll) { () -> [AuxBus.Strip]? in
                sample()
                guard let now = last, now == previous,
                      AuxBus.unlinked(before: before, now: now, source: source, original: receipt.original, via: receipt.via)
                else { return nil }
                return now
            }
            let mismatch = "The Mixer did not verify just the requested disconnection. The Aux stays. Inspect it before the next write."
            guard let unlinked else { return unsure(.readbackMismatch, mismatch, "source_or_peer_mismatch") }
            guard await journal.owns(claim) else { return unsure(.readbackMismatch, mismatch, "journal") }
            var refusal = "drawing"
            guard let disconnected = auxDrawing(runtime: ax, peers: peers, onRefusal: { refusal = $0 },
                                                strips: { whole.strips(runtime: ax) }) else {
                sample()
                return unsure(.readbackMismatch, mismatch, refusal)
            }
            guard disconnected.routes == unlinked else {
                sample()
                return unsure(.readbackMismatch, mismatch, "routes_after_unlink")
            }
            guard disconnected.follows(start) else {
                return unsure(.readbackMismatch, mismatch, "identity")
            }
            if let failure = drawingFailure(disconnected) {
                if failure == "routes" || failure == "identity" || failure == "aux_routing" { sample() }
                return unsure(.readbackMismatch, mismatch, failure)
            }
            extras["connection_removed"] = true
            extras["aux_removed"] = false
            guard let aux else {
                return .success(HonestContract.encodeStateA(extras: extras))
            }

            // The Aux: selected in the Mixer, then the Mixer's own Edit > Delete.
            baseline = disconnected
            let target = disconnected.elements[aux]
            guard let active = whole.rebound(), disconnected.held(in: active, runtime: ax),
                  await selectOnly(target, in: active, timing: timing, runtime: ax) else {
                return unsure(.readbackUnavailable, "The connection is gone, but the Aux could not be selected by itself. It stays.", "selection")
            }
            guard let edit = mixerMenuButton(AXLocalePolicy.editMenuBar, in: active.pane, runtime: ax),
                  let menu = await MixerPopup.open(edit.button, in: edit.hosts, timing: timing, runtime: ax) else {
                return unsure(.readbackUnavailable, "The connection is gone, but the Mixer's Edit menu did not open. The Aux stays.", "edit_menu")
            }
            let deletes = AXHelpers.getChildren(menu.menu, runtime: ax).filter {
                AXHelpers.getAttribute($0, kAXIdentifierAttribute as String, runtime: ax) as String? == "delete:"
                    && AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: ax) as Bool? == true
            }
            let ownsDelete = await journal.owns(claim)
            let failure = ownsDelete && deletes.count == 1 ? drawingFailure(disconnected, excluding: menu) : "delete_precondition"
            guard failure == nil, menu.isOpen(runtime: ax),
                  isSelectedOnly(target, in: active.mixer, runtime: ax) else {
                _ = await menu.close(timing: timing, runtime: ax)
                return unsure(.readbackUnavailable, "The connection is gone, but the Mixer's Edit menu offers no Delete for just the Aux. It stays.", failure ?? "delete_precondition")
            }
            guard OperationTraceContext.admitMenuChoice() else {
                extras["menu_closed"] = await menu.close(timing: timing, runtime: ax)
                return unsure(.readbackUnavailable, "The connection is gone. The Aux was not deleted.", "delete_stopped")
            }
            _ = AXHelpers.performAction(deletes[0], kAXPressAction as String, runtime: ax)
            _ = await menu.close(chosen: true, timing: timing, runtime: ax)
            var rest = unlinked
            rest.remove(at: aux)
            deleting = aux
            samples = 0
            previous = nil
            last = nil
            live = nil
            peers = await exposeRedrawnAuxPeers(whole, expected: rest, source: source > aux ? source - 1 : source, bus: receipt.bus,
                outputEdge: outputEdge, extras: &extras, runtime: runtime, timing: timing, current: current)
            let gone = await poll(timing.landing, every: timing.poll) { () -> Bool? in
                guard !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked,
                      document(of: whole.window, runtime: runtime) == receipt.document,
                      AXLogicProElements.trackNames(runtime: runtime) == receipt.tracks else { return false }
                sample()
                guard let last, AuxBus.uniformRows(last) else { return nil }
                return last == rest && last == previous ? true : nil
            }
            guard gone == true, await journal.owns(claim), current(),
                  let survivors = auxDrawing(whole, runtime: ax, peers: peers), survivors.routes == rest,
                  survivors.follows(disconnected, deleted: aux), current() else {
                return unsure(.readbackMismatch, gone == false ? "A dialog or project change interrupted verification. Inspect the project and logic_system dialog_state."
                    : "Delete was chosen, but the Mixer does not show just the Aux gone.",
                    gone == false ? "dialog_or_project" : (gone == nil ? "source_or_peer_mismatch" : "ownership_after_delete"))
            }
            extras["aux_removed"] = true
            // Delete consumed the exclusively selected Aux. A divergent group
            // cannot be replayed, so leave the surviving source selected.
            if whole.divergent, let active = whole.rebound(), survivors.held(in: active, runtime: ax) {
                let survivor = survivors.elements[source > aux ? source - 1 : source]
                let selected = await selectOnly(survivor, in: active, timing: timing, runtime: ax)
                extras["target_left_selected"] = selected && alone(survivor, active.mixer)
            }
            return .success(HonestContract.encodeStateA(extras: extras))
            }
        }
    }

    static func isSelectedOnly(_ strip: AXUIElement, in mixer: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        let chosen: [AXUIElement]? = AXHelpers.getAttribute(mixer, kAXSelectedChildrenAttribute as String, runtime: runtime)
        return chosen?.count == 1 && CFEqual(chosen![0], strip)
    }

    static func selectOnly(_ strip: AXUIElement, in whole: WholeMixer, timing: MixerPopupTiming, runtime: AXHelpers.Runtime) async -> Bool {
        if isSelectedOnly(strip, in: whole.mixer, runtime: runtime) { return true }
        whole.borrowingSelection()
        _ = AXHelpers.setAttribute(whole.mixer, kAXSelectedChildrenAttribute as String, [strip] as CFArray, runtime: runtime)
        return await poll(timing.popup, every: timing.poll) { isSelectedOnly(strip, in: whole.mixer, runtime: runtime) ? true : nil } == true
    }

    /// One of the Mixer's own menu buttons, and where Logic may hang its menu: the button, its parents, the pane.
    static func mixerMenuButton(_ label: AXLocalePolicy.LabelSet, in pane: AXUIElement,
                                runtime: AXHelpers.Runtime) -> (button: AXUIElement, hosts: [AXUIElement])? {
        func search(_ element: AXUIElement, _ path: [AXUIElement], _ depth: Int) -> [(AXUIElement, [AXUIElement])] {
            AXHelpers.getChildren(element, runtime: runtime).flatMap { child -> [(AXUIElement, [AXUIElement])] in
                let role = AXHelpers.getRole(child, runtime: runtime)
                if role == kAXMenuButtonRole as String {
                    let title = AXHelpers.getTitle(child, runtime: runtime) ?? AXHelpers.getDescription(child, runtime: runtime) ?? ""
                    return label.containsNormalized(title) ? [(child, [child] + path)] : []
                }
                return depth > 0 && role == kAXGroupRole as String ? search(child, [child] + path, depth - 1) : []
            }
        }
        let found = search(pane, [pane], 2)
        return found.count == 1 ? (found[0].0, found[0].1) : nil
    }
}
