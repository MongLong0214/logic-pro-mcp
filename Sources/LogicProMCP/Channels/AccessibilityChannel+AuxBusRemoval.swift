@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// `remove_aux_bus_verified` (#967): takes back what one `ensure_aux_bus_verified` made, the connection first and then
    /// the Aux. Anything the user changed on either since, or another strip that uses the bus, and nothing is touched.
    static func removeAuxBus(
        params: [String: String], runtime: AXLogicProElements.Runtime = .production,
        timing: MixerPopupTiming = .live
    ) async -> ChannelResult {
        let ax = runtime.ax
        var extras: [String: Any] = ["operation": "mixer.remove_aux_bus_verified", "write_attempted": false]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras.merging(more) { $1 }))
        }
        func unsure(_ reason: HonestContract.UncertainReason, _ hint: String) -> ChannelResult {
            extras["hint"] = hint
            extras["safe_to_retry"] = false
            extras["left"] = "inspect_source_and_aux"
            return .success(HonestContract.encodeStateB(reason: reason, extras: extras))
        }
        guard let id = params["receipt"], let execution = AuxBus.execution, execution.key == "remove_" + id,
              let journal = execution.journal, let claim = execution.claim,
              case .completed(let outcome)? = await journal.record(for: id),
              let receipt = outcome.auxReceipt, receipt.id == id else {
            return refuse(.staleSnapshot, "No retained creation outcome in this session. Inspect the Mixer. Nothing was removed.")
        }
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
            guard let before = whole.routing(runtime: ax), let elements = whole.strips(runtime: ax), elements.count == before.count else {
                return refuse(.readbackUnavailable, "The Mixer's strips did not all read. Nothing was removed.")
            }

            // Everything still as it was left?
            let sources = before.indices.filter { before[$0] == receipt.source }
            guard sources.count == 1, let source = sources.first, CFEqual(elements[source], receipt.sourceElement) else {
                return refuse(.staleSnapshot, "The strip '\(receipt.source.name ?? "?")' no longer reads as this call left it: its sends, output, input or name changed. "
                    + "What was made stays.", ["left": "everything"])
            }
            var aux: Int?
            if let created = receipt.created {
                guard whole.canRestoreSelection else {
                    return refuse(.readbackUnavailable, "The Mixer selection did not read. Nothing was removed.")
                }
                let readers = AuxBus.receivers(of: receipt.bus, in: before)
                guard readers.count == 1, let owned = receipt.aux, CFEqual(owned, elements[readers[0]]), let face = auxFace(of: elements[readers[0]], runtime: runtime) else {
                    return refuse(.staleSnapshot, "Bus \(receipt.bus) is no longer read by just the Aux that was made. What was made stays.",
                                  ["left": "everything", "receivers": readers])
                }
                guard face == created else {
                    return refuse(.staleSnapshot, "The Aux was changed since it was made. It stays, and so does its connection.",
                                  ["left": "everything", "changed_since": created.changes(to: face)])
                }
                let unread = before.indices.filter { $0 != source && !before[$0].unknown.isEmpty }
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
                guard tracks == receipt.tracks, !tracks.values.contains(where: { $0 == face.routing.name }) else {
                    return refuse(.staleSnapshot, "The Arrange headers changed or a track has the name of the Aux; it can hold automation. What was made stays.", ["left": "everything"])
                }
                aux = readers[0]
            }

            func stillOwned(_ routes: [AuxBus.Strip]) -> Bool {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil, auxStopped(runtime),
                      document(of: whole.window, runtime: runtime) == receipt.document,
                      !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked,
                      AXLogicProElements.trackNames(runtime: runtime) == receipt.tracks,
                      whole.routing(runtime: ax) == routes, let now = whole.strips(runtime: ax),
                      now.count == routes.count, CFEqual(now[source], receipt.sourceElement) else { return false }
                guard let aux else { return true }
                guard let owned = receipt.aux, CFEqual(now[aux], owned) else { return false }
                return auxFace(of: owned, runtime: runtime) == receipt.created
            }
            if receipt.via == .output, case .bus(let original)? = receipt.outputBefore,
               case .refused = busCheck(into: original, from: source, strips: elements, runtime: ax) {
                return refuse(.staleSnapshot, "Restoring the original bus is no longer safe. Nothing was removed.")
            }

            // The connection.
            let slot = auxConnectionSlot(receipt.via, bus: receipt.bus, strip: elements[source], route: before[source], runtime: ax)
            guard let slot, let popup = await MixerPopup.open(slot, in: [whole.mixer], timing: timing, runtime: ax) else {
                return refuse(.elementNotFound, "The slot of the connection opened no menu. Nothing was removed.")
            }
            let choice: OutputMenuChoice = receipt.via == .send ? sendRemovalMenuChoice(in: popup.menu, runtime: ax)
                : receipt.outputBefore.map { outputMenuChoice(for: $0, in: popup.menu, runtime: ax) } ?? .notOffered(offered: [])
            guard case .item(let item, _) = choice, await journal.owns(claim),
                  auxConnectionChecks(receipt.via, bus: receipt.bus, menu: popup.menu, runtime: ax) == receipt.sourceChecks,
                  stillOwned(before), popup.isOpen(runtime: ax),
                  AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: ax) as Bool? == true else {
                let closed = await popup.close(timing: timing, runtime: ax)
                return refuse(.staleSnapshot, "The menu does not offer the way back, or the Mixer changed while it was open. Nothing was removed.", ["menu_closed": closed])
            }
            extras["write_attempted"] = true
            _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: ax)
            extras["menu_closed"] = await popup.close(chosen: true, timing: timing, runtime: ax)
            var last: [AuxBus.Strip]?
            let unlinked = await poll(timing.landing, every: timing.poll) { () -> [AuxBus.Strip]? in
                let now = whole.routing(runtime: ax)
                defer { last = now }
                guard let now, now == last, now.count == before.count,
                      now.indices.allSatisfy({ $0 == source || now[$0] == before[$0] }),
                      now[source] == receipt.original else { return nil }
                return now
            }
            guard let unlinked, await journal.owns(claim), stillOwned(unlinked) else {
                return unsure(.readbackMismatch, "The connection was taken back, but the Mixer does not show just that. The Aux stays. Look at the Mixer before the next write.")
            }
            extras["connection_removed"] = true
            extras["aux_removed"] = false
            guard let aux else {
                return .success(HonestContract.encodeStateA(extras: extras))
            }

            // The Aux: selected in the Mixer, then the Mixer's own Edit > Delete.
            guard let strips = whole.strips(runtime: ax), strips.count == unlinked.count,
                  await selectOnly(strips[aux], in: whole, timing: timing, runtime: ax) else {
                return unsure(.readbackUnavailable, "The connection is gone, but the Aux could not be selected by itself. It stays.")
            }
            guard let edit = mixerMenuButton(AXLocalePolicy.editMenuBar, in: whole.pane, runtime: ax),
                  let menu = await MixerPopup.open(edit.button, in: edit.hosts, timing: timing, runtime: ax) else {
                return unsure(.readbackUnavailable, "The connection is gone, but the Mixer's Edit menu did not open. The Aux stays.")
            }
            let deletes = AXHelpers.getChildren(menu.menu, runtime: ax).filter {
                AXHelpers.getAttribute($0, kAXIdentifierAttribute as String, runtime: ax) as String? == "delete:"
                    && AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: ax) as Bool? == true
            }
            guard deletes.count == 1, await journal.owns(claim), stillOwned(unlinked), menu.isOpen(runtime: ax),
                  isSelectedOnly(strips[aux], in: whole.mixer, runtime: ax) else {
                _ = await menu.close(timing: timing, runtime: ax)
                return unsure(.readbackUnavailable, "The connection is gone, but the Mixer's Edit menu offers no Delete for just the Aux. It stays.")
            }
            _ = AXHelpers.performAction(deletes[0], kAXPressAction as String, runtime: ax)
            _ = await menu.close(chosen: true, timing: timing, runtime: ax)
            var rest = unlinked
            rest.remove(at: aux)
            last = nil
            let gone = await poll(timing.landing, every: timing.poll) { () -> Bool? in
                guard !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked,
                      document(of: whole.window, runtime: runtime) == receipt.document,
                      AXLogicProElements.trackNames(runtime: runtime) == receipt.tracks else { return false }
                let now = whole.routing(runtime: ax)
                defer { last = now }
                return now == rest && now == last ? true : nil
            }
            guard gone == true, await journal.owns(claim), auxStopped(runtime),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let survivors = whole.strips(runtime: ax),
                  survivors.elementsEqual(elements.indices.filter { $0 != aux }.map { elements[$0] }, by: { CFEqual($0, $1) }),
                  whole.routing(runtime: ax) == rest else {
                return unsure(.readbackMismatch, gone == false ? "A dialog or project change interrupted verification. Inspect the project and logic_system dialog_state."
                    : "Delete was chosen, but the Mixer does not show just the Aux gone.")
            }
            extras["aux_removed"] = true
            return .success(HonestContract.encodeStateA(extras: extras))
        }
    }

    static func isSelectedOnly(_ strip: AXUIElement, in mixer: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        let chosen: [AXUIElement]? = AXHelpers.getAttribute(mixer, kAXSelectedChildrenAttribute as String, runtime: runtime)
        return chosen?.count == 1 && CFEqual(chosen![0], strip)
    }

    static func selectOnly(_ strip: AXUIElement, in whole: WholeMixer, timing: MixerPopupTiming, runtime: AXHelpers.Runtime) async -> Bool {
        if isSelectedOnly(strip, in: whole.mixer, runtime: runtime) { return true }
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
