@preconcurrency import ApplicationServices
import Foundation

// A receipt can only narrow a fresh resolution. Never serialize native AX handles.
private struct SideChainReceipt: @unchecked Sendable {
    let document: String
    let elements: [AXUIElement]
    let current: SideChainSource
    let restore: SideChainSource
    let checkedTitle: String
    let restoreTitle: String

    func matches(_ other: Self) -> Bool {
        document.utf8.elementsEqual(other.document.utf8) && current == other.current && restore == other.restore
            && checkedTitle.utf8.elementsEqual(other.checkedTitle.utf8)
            && restoreTitle.utf8.elementsEqual(other.restoreTitle.utf8)
            && elements.count == other.elements.count && zip(elements, other.elements).allSatisfy { CFEqual($0, $1) }
    }
}

private let sideChainReceipts = RoutingReceipts<SideChainReceipt>()

final class RoutingReceipts<Receipt: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [(String, Receipt)] = []

    func issue(_ receipt: Receipt) -> String {
        lock.withLock {
            let id = UUID().uuidString
            if held.count == 64 { held.removeFirst() }
            held.append((id, receipt))
            return id
        }
    }

    func take(_ id: String) -> Receipt? {
        lock.withLock {
            guard let index = held.firstIndex(where: { $0.0 == id }) else { return nil }
            return held.remove(at: index).1
        }
    }
}

extension AccessibilityChannel {
    /// The Side Chain pop-up of a plug-in window: by its help, or without any help by the caption that follows it.
    static func sideChainPopUp(in window: AXUIElement, runtime ax: AXHelpers.Runtime) -> AXUIElement? {
        let children = AXHelpers.getChildren(window, runtime: ax)
        func isPopUp(_ element: AXUIElement) -> Bool { AXHelpers.getRole(element, runtime: ax) == kAXPopUpButtonRole as String }
        let helps = children.map { (AXHelpers.getAttribute($0, kAXHelpAttribute as String, runtime: ax) as String?) ?? "" }
        let found = helps.contains { !$0.isEmpty }
            ? zip(children, helps).filter { isPopUp($0) && AXLocalePolicy.sideChainPopupHelp.containsAny(in: $1) }.map(\.0)
            : zip(children, children.dropFirst()).filter { popUp, caption in
                isPopUp(popUp) && AXHelpers.getRole(caption, runtime: ax) == kAXStaticTextRole as String
                    && AXLocalePolicy.sideChainCaption.matches(AXHelpers.getAttribute(caption, kAXValueAttribute as String, runtime: ax))
            }.map(\.0)
        return found.count == 1 ? found[0] : nil
    }

    /// `get_side_chain_verified` and `set_side_chain_verified` (#291 R4): the Side Chain pop-up in the header of the
    /// plug-in's window. The pop-up's own text stays on the old source after a choice (LB-158), so the source is the
    /// entry the menu marks, read again from a menu opened anew. A window opened for this is closed again.
    static func sideChain(
        params: [String: String], writing: Bool, runtime: AXLogicProElements.Runtime = .production, timing: MixerPopupTiming = .live,
        scanDeadline: ContinuousClock.Instant? = nil
    ) async -> ChannelResult {
        let ax = runtime.ax
        func remaining(_ seconds: Double) -> Double {
            guard let scanDeadline else { return seconds }
            return min(seconds, max(0, (scanDeadline - ContinuousClock.now) / .seconds(1)))
        }
        func scanningAllowed() -> Bool {
            scanDeadline == nil || (remaining(1) > 0 && OperationTraceContext.canPrepareMenu)
        }
        var extras: [String: Any] = ["operation": writing ? "mixer.set_side_chain_verified" : "mixer.get_side_chain_verified", "write_attempted": false]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras.merging(more) { $1 }))
        }
        let track = params["track"].flatMap(Int.init)
        let wanted = params["source"].flatMap(SideChainSource.init(token:)), expected = params["expected_current"].flatMap(SideChainSource.init(token:))
        guard AXMixerStripBinding.current != nil || (track ?? -1) >= 0, let slotIndex = params["slot"].flatMap(Int.init),
              let plugin = params["plugin_name"], !writing || wanted != nil else {
            return refuse(.invalidParams, "This needs 'track' or 'target_ref', 'slot', 'plugin_name'" + (writing ? " and 'source'." : "."))
        }
        extras.merge(["slot": slotIndex, "plugin_name": plugin]) { $1 }
        guard !writing || auxStopped(runtime) else {
            return refuse(.unsupportedState, "Logic is playing or recording, or its transport did not read. Nothing was changed.")
        }
        guard let shown = await ShownMixer.show(runtime: runtime, timing: timing) else {
            return refuse(.elementNotFound, "The Mixer did not read, or is hidden and its button is not in the control bar. Nothing was opened.")
        }
        let mixer = shown.mixer
        let answer = await work()
        return mergingInventoryExtras(["mixer_view_restored": shown.restore(runtime: runtime)], into: answer)

        func work() async -> ChannelResult {
            var unproved = ""
            guard let (position, strip) = AXPluginTrackBinding.requestedStrip(track: track ?? -1, mixer: mixer, runtime: runtime, onRefusal: { unproved = $0 }),
                  case .success(let name?) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: ax) else {
                return refuse(.elementNotFound, AXPluginTrackBinding.unprovedStripHint, ["strip_unproved_reason": unproved])
            }
            extras["mixer_strip_index"] = position
            guard let slots = verifiedInsertSlots(in: strip, runtime: ax), slots.indices.contains(slotIndex),
                  let observed = slots[slotIndex].name, removeTargetMatches(expected: plugin, observed: observed) else {
                return refuse(.targetPluginMismatch, "Slot \(slotIndex) of this strip does not hold '\(plugin)'. Nothing was opened.")
            }

            func namedTrack(_ title: String) -> AXPluginTrackBinding.Binding? {
                guard case .found(let project) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
                      case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: project, runtime: runtime) else { return nil }
                for (index, header) in headers.enumerated() {
                    guard case .success(let label?) = AXValueExtractors.extractTrackNameResult(from: header, runtime: ax) else { return nil }
                    if label.utf8.elementsEqual(title.utf8) {
                        guard let held = AXPluginTrackBinding.resolve(track: index, mixer: mixer, runtime: runtime),
                              CFEqual(held.window, project), CFEqual(held.header, header),
                              held.trackName.utf8.elementsEqual(title.utf8) else { return nil }
                        return held
                    }
                }
                return nil
            }
            func ownsExistingEditor() -> Bool {
                guard let target = namedTrack(name), !target.ambiguousEditorTitle,
                      CFEqual(target.strip, strip) else { return false }
                return true
            }
            // The window: one that is open already, or the slot's own Open. The first press can do nothing on a new project.
            func editor() -> AXLogicProElements.PluginWindowMatch {
                AXLogicProElements.pluginWindowMatch(forTrackName: name, matchingPluginID: observed, matchingObservedPluginName: observed,
                                                     matchingSliderDescription: nil, requiringMatchingSlider: false, runtime: runtime)
            }
            func openWindow() -> AXUIElement? { if case .unique(let window) = editor() { return window } else { return nil } }
            let twins = slots.filter { $0.name.map { removeTargetMatches(expected: plugin, observed: $0) } == true }.count > 1
            var window: AXUIElement?
            switch editor() {
            case .none: window = nil
            case .unique(let existing): window = existing
            default: return refuse(.readbackUnavailable, "The plug-in editor could not be identified uniquely.")
            }
            let opened = window == nil
            if window != nil, twins || !ownsExistingEditor() {
                return refuse(.duplicatePluginEditorAlreadyOpen, "The existing editor cannot be attributed to this insert. Close it first.")
            }
            if window == nil {
                // LB-190: Open can redraw after a swallowed press. Only its
                // button may change. Never press a cached button on retry.
                for attempt in 0..<2 where window == nil {
                    if scanDeadline != nil, let execution = AuxBus.execution, let journal = execution.journal {
                        if let claim = execution.claim, !(await journal.owns(claim)) {
                            return refuse(.cancelled, "Aux scan lost its journal claim.")
                        }
                        if let repair = ApprovedSessionRepair.current,
                           !(await ApprovedSessionRepair.parentAllowsChoice(journal, key: repair.plan.idempotencyKey)) {
                            return refuse(.cancelled, "The approved repair stopped before opening the editor.")
                        }
                    }
                    if attempt > 0 {
                        guard let (index, held) = AXPluginTrackBinding.requestedStrip(
                            track: track ?? -1, mixer: mixer, runtime: runtime),
                              index == position, CFEqual(held, strip),
                              case .success(let currentName?) = AXPluginInstanceIdentity.stripNameResult(held, runtime: ax),
                              currentName.utf8.elementsEqual(name.utf8),
                              let now = verifiedInsertSlots(in: held, runtime: ax), now.indices.contains(slotIndex),
                              CFEqual(now[slotIndex].element, slots[slotIndex].element),
                              now[slotIndex].name == observed else {
                            return refuse(.staleSnapshot, "The strip or insert could not be confirmed. Open was not retried.")
                        }
                        switch editor() {
                        case .unique(let late): window = late; continue
                        case .none: break
                        default: return refuse(.windowOpenFailed, "The editor could not be identified before retry.")
                        }
                    }
                    let controls = rankedPluginSlotOpenControls(in: slots[slotIndex].element, runtime: ax)
                        .filter { $0.rank == 0 }
                    guard controls.count == 1, let target = controls.first?.element else {
                        return refuse(.windowOpenFailed, "The slot shows no single control that opens the plug-in's window.")
                    }
                    guard scanningAllowed() else {
                        return refuse(.cancelled, "Aux dependency scan stopped before opening the editor.")
                    }
                    _ = AXHelpers.performAction(target, kAXPressAction as String, runtime: ax)
                    window = await poll(remaining(1.5), every: timing.poll) { openWindow() }
                }
            }
            guard let window else { return refuse(.windowOpenFailed, "The plug-in's window did not open, or cannot be told from another one.") }
            func done(_ result: ChannelResult) async -> ChannelResult {
                guard opened else { return result }
                if let close: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute as String, runtime: ax) {
                    _ = AXHelpers.performAction(close, kAXPressAction as String, runtime: ax)
                    _ = await poll(timing.popup, every: timing.poll) { openWindow() == nil ? true : nil }
                }
                return mergingInventoryExtras(["window_closed": openWindow() == nil], into: result)
            }

            func popUp() -> AXUIElement? { sideChainPopUp(in: window, runtime: ax) }
            guard scanningAllowed(), let initialSelector = await poll(remaining(1), every: timing.poll, { popUp() }) else {
                return await done(refuse(.paramControlNotFound, "'\(observed)' shows no Side Chain pop-up in its window: this plug-in has none, or its header is hidden. Nothing was changed."))
            }
            guard case .found(let projectWindow) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
                  case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(projectWindow, runtime: runtime) else {
                return await done(refuse(.readbackUnavailable, "The Side Chain project is unreadable."))
            }
            var selector = initialSelector
            var selectorLabel: String? = AXHelpers.getAttribute(initialSelector, kAXValueAttribute as String, runtime: ax)
            func insertCurrent() -> Bool {
                guard case .found(let main) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
                      CFEqual(main, projectWindow),
                      case .success(let path?) = AXLogicProElements.projectPickerDocumentRead(main, runtime: runtime),
                      path.utf8.elementsEqual(document.utf8),
                      opened || ownsExistingEditor(), let current = openWindow(), CFEqual(current, window),
                      let (index, held) = AXPluginTrackBinding.requestedStrip(track: track ?? -1, mixer: mixer, runtime: runtime),
                      index == position, CFEqual(held, strip),
                      case .success(let label?) = AXPluginInstanceIdentity.stripNameResult(held, runtime: ax),
                      label.utf8.elementsEqual(name.utf8),
                      let now = verifiedInsertSlots(in: held, runtime: ax), now.indices.contains(slotIndex),
                      now.count == slots.count, now.map(\.name) == slots.map(\.name),
                      now[slotIndex].name == observed else { return false }
                return CFEqual(now[slotIndex].element, slots[slotIndex].element)
            }
            func receiverCurrent() -> Bool {
                insertCurrent() && popUp().map { CFEqual($0, selector) } == true
            }
            func reacquireSelector(afterChoice: Bool = false, checked: String? = nil) -> Bool {
                // Logic can leave the popup title stale and bring it up to date later (13.0.1). The checked entry in
                // this insert's menu is the source witness, including on replay: `checked` is its title.
                guard let current = routingControlAfterMenu(ownerCurrent: insertCurrent,
                    resolve: popUp, endpointMatches: { control in
                        let label: String? = AXHelpers.getAttribute(control, kAXValueAttribute as String, runtime: ax)
                        guard scanningAllowed() else { return false }
                        if !afterChoice, label != selectorLabel {
                            let shown = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            guard let checked, SideChainSource.caption(shown, names: checked) else {
                                Log.info("Side chain selector refused: caption changed and does not name the checked source", subsystem: "ax")
                                return false
                            }
                        }
                        selectorLabel = label
                        return true
                    }) else { return false }
                selector = current
                return true
            }
            func menu() async -> (popup: MixerPopup, entries: [SideChainSource.Entry], items: [AXUIElement])? {
                guard receiverCurrent(), scanningAllowed() else { return nil }
                var opening = timing
                opening.popup = remaining(timing.popup)
                guard let popup = await MixerPopup.open(selector, in: [selector, window], timing: opening, runtime: ax) else { return nil }
                guard let read = sideChainEntries(in: popup.menu, runtime: ax) else {
                    _ = await popup.close(timing: timing, runtime: ax)
                    return nil
                }
                return (popup, read.map(\.0), read.map(\.1))
            }
            guard let first = await menu() else {
                return await done(refuse(.readbackUnavailable, "The Side Chain pop-up opened no menu that reads whole. Nothing was changed."))
            }
            guard let before = SideChainSource.current(in: first.entries),
                  receiverCurrent() else {
                _ = await first.popup.close(timing: timing, runtime: ax)
                return await done(refuse(.readbackUnavailable, "The Side Chain menu marks no single source. Nothing was changed."))
            }
            extras["before"] = before.source?.json ?? ["title": before.title]
            extras["verify_source"] = "ax_side_chain_menu_checkmark"
            guard writing, let wanted else {
                guard await first.popup.close(timing: timing, runtime: ax), reacquireSelector(checked: before.title) else {
                    return await done(refuse(.readbackUnavailable, "The selector did not survive menu cleanup."))
                }
                extras["source"] = extras.removeValue(forKey: "before")
                extras["title"] = before.title
                extras["offered"] = first.entries.filter(\.inSubmenu).map(\.title)
                return await done(.success(HonestContract.encodeStateA(extras: extras)))
            }
            let chosen = wanted.matches(in: first.entries)
            func leave(_ error: HonestContract.FailureError, _ hint: String) async -> ChannelResult {
                _ = await first.popup.close(timing: timing, runtime: ax)
                return await done(refuse(error, hint + " Nothing was changed.", ["offered": first.entries.filter(\.inSubmenu).map(\.title)]))
            }
            guard let original = before.source, original.matches(in: first.entries).count == 1 else {
                return await leave(.readbackUnavailable, "The checked source is not uniquely reversible.")
            }
            if params["inverse_id"] != nil, expected == nil || before.source == wanted {
                return await leave(.staleSnapshot, "The inverse no longer has its expected source.")
            }
            if let expected, before.source != expected { return await leave(.staleSnapshot, "The side chain does not stand at expected_current.") }
            if before.source == wanted {
                guard await first.popup.close(timing: timing, runtime: ax), reacquireSelector(checked: before.title) else {
                    return await done(refuse(.readbackUnavailable, "The selector did not survive menu cleanup."))
                }
                extras.merge(["changed": false, "after": wanted.json]) { $1 }
                return await done(.success(HonestContract.encodeStateA(extras: extras)))
            }
            guard chosen.count == 1 else {
                return await leave(chosen.isEmpty ? .elementNotFound : .ambiguousTargetName, chosen.isEmpty
                    ? "Logic does not offer this source here. It lists a bus only once a strip uses it." : "Logic offers \(chosen.count) sources of that name.")
            }
            let selectedTitle = first.entries[chosen[0]].title
            func receipt(reversed: Bool) -> SideChainReceipt? {
                guard case .found(let project) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
                      case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(project, runtime: runtime) else { return nil }
                var elements = [project, mixer, strip, slots[slotIndex].element]
                if AXMixerStripBinding.current == nil {
                    guard let track, let receiver = AXPluginTrackBinding.resolve(track: track, mixer: mixer, runtime: runtime),
                          CFEqual(receiver.window, project), CFEqual(receiver.strip, strip) else { return nil }
                    elements.append(receiver.header)
                }
                let current = reversed ? wanted : original
                let restore = reversed ? original : wanted
                for source in [current, restore] {
                    if case .track(let label) = source {
                        guard let held = namedTrack(label), CFEqual(held.window, project) else { return nil }
                        elements += [held.header, held.strip]
                    }
                }
                return SideChainReceipt(document: document, elements: elements, current: current, restore: restore,
                    checkedTitle: reversed ? selectedTitle : before.title, restoreTitle: reversed ? before.title : selectedTitle)
            }
            guard let inverseBinding = receipt(reversed: true) else {
                return await leave(.readbackUnavailable, "The project or side-chain source could not be bound.")
            }
            func bindingUnchanged() -> Bool {
                receipt(reversed: true).map(inverseBinding.matches) == true
            }
            if let id = params["inverse_id"] {
                guard let held = sideChainReceipts.take(id), let now = receipt(reversed: false), held.matches(now) else {
                    return await leave(.staleSnapshot, "The original project, insert or side-chain source changed.")
                }
            }
            guard receiverCurrent(), auxStopped(runtime), bindingUnchanged(), first.popup.isOpen(runtime: ax),
                  let live = sideChainEntries(in: first.popup.menu, runtime: ax),
                  live.map(\.0) == first.entries, CFEqual(live[chosen[0]].1, first.items[chosen[0]]),
                  AXHelpers.getAttribute(first.items[chosen[0]], kAXEnabledAttribute as String, runtime: ax) as Bool? == true,
                  !Task.isCancelled else {
                return await leave(.staleSnapshot, "The window changed while its menu was open.")
            }
            guard OperationTraceContext.admitMenuChoice() else {
                return await leave(OperationTraceContext.menuChoiceError, "Stopped before choosing a side chain.")
            }
            extras["write_attempted"] = true
            _ = AXHelpers.performAction(first.items[chosen[0]], kAXPressAction as String, runtime: ax)
            func uncertain(_ hint: String) async -> ChannelResult {
                extras["hint"] = hint
                return await done(.success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)))
            }
            guard await first.popup.close(chosen: true, timing: timing, runtime: ax),
                  !Task.isCancelled, reacquireSelector(afterChoice: true), let second = await menu() else {
                return await uncertain("The source was chosen, but the menu did not read again.")
            }
            let restore = original.matches(in: second.entries)
            let reversible = restore.count == 1 && second.entries[restore[0]].title.utf8.elementsEqual(before.title.utf8)
                && AXHelpers.getAttribute(second.items[restore[0]], kAXEnabledAttribute as String, runtime: ax) as Bool? == true
            guard let after = SideChainSource.current(in: second.entries),
                  await second.popup.close(timing: timing, runtime: ax), reacquireSelector(checked: after.title),
                  let actual = after.source, actual.matches(in: second.entries).count == 1 else {
                return await uncertain("The original selector or its unique checked source was lost.")
            }
            extras.merge(["after": actual.json, "changed": actual != original]) { $1 }
            guard actual == wanted, after.title.utf8.elementsEqual(selectedTitle.utf8) else {
                extras["hint"] = "The source was chosen, but the menu marks another one."
                return await done(.success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras)))
            }
            guard bindingUnchanged() else { return await uncertain("The original binding changed.") }
            guard reversible else { return await uncertain("The original source is no longer uniquely selectable.") }
            var inverse: [String: Any] = ["slot": slotIndex, "plugin_name": plugin,
                "inverse_id": sideChainReceipts.issue(inverseBinding), "source": original.json, "expected_current": wanted.json]
            if let ref = params["target_ref"] { inverse["target_ref"] = ref }
            else if let track { inverse["track"] = track }
            else { extras["inverse_requires_original_target_ref"] = true }
            extras["inverse"] = ["tool": "logic_mixer", "command": "set_side_chain_verified", "params": inverse]
            return await done(.success(HonestContract.encodeStateA(extras: extras)))
        }
    }

    /// Every titled entry without a submenu, first level and below; nil when a part of the menu did not read.
    private static func sideChainEntries(in menu: AXUIElement, runtime: AXHelpers.Runtime, below: Bool = false,
                                         depth: Int = 0) -> [(SideChainSource.Entry, AXUIElement)]? {
        guard depth <= 3, let children = AXLogicProElements.childrenIfRead(menu, runtime: runtime) else { return nil }
        var found: [(SideChainSource.Entry, AXUIElement)] = []
        for item in children {
            guard let role = AXHelpers.getRole(item, runtime: runtime) else { return nil }
            guard role == kAXMenuItemRole as String else { continue }
            guard let inside = AXLogicProElements.childrenIfRead(item, runtime: runtime) else { return nil }
            let submenus = inside.filter { AXHelpers.getRole($0, runtime: runtime) == kAXMenuRole as String }
            guard submenus.count <= 1 else { return nil }
            if let submenu = submenus.first {
                guard let more = sideChainEntries(in: submenu, runtime: runtime, below: true, depth: depth + 1) else { return nil }
                found += more
                continue
            }
            let title = AXHelpers.getTitle(item, runtime: runtime) ?? ""
            guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let mark: String? = AXHelpers.getAttribute(item, "AXMenuItemMarkChar", runtime: runtime)
            found.append((.init(title: title, inSubmenu: below, checked: mark?.isEmpty == false), item))
        }
        return found
    }

    enum StripRenameFailure: String {
        case fieldNotFound = "field_not_found"
        case notCurrent = "not_current"
        case editorNotFocused = "editor_not_focused"
        case valueRefused = "value_refused"
        case notReadBack = "not_read_back"
    }

    /// LB-159 also wrote the outer field. Here only the focused editor takes the value.
    /// A fresh read after focus leaves the editor outweighs an AX error on the write.
    static func renameStrip(_ strip: AXUIElement, at index: Int, to name: String, in whole: WholeMixer, timing: MixerPopupTiming,
                            beforePopups: AXUIElement?, runtime: AXLogicProElements.Runtime,
                            isCurrent: () -> Bool) async -> StripRenameFailure? {
        let ax = runtime.ax
        func reads() -> Bool {
            guard let strips = whole.strips(runtime: ax), strips.indices.contains(index),
                  case .success(let now?) = AXPluginInstanceIdentity.stripNameResult(strips[index], runtime: ax) else { return false }
            return now.utf8.elementsEqual(name.utf8)
        }
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return .notCurrent }
        func focus() -> AXUIElement? { AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: ax) }

        // A descendant of the pane can be a group, strip or individual control.
        // A detached element is not a proven return point in this window.
        func inMixer(_ item: AXUIElement) -> Bool? {
            var node = item
            for _ in 0..<24 {
                if CFEqual(node, whole.pane) || CFEqual(node, whole.mixer) { return true }
                if CFEqual(node, whole.window) { return false }
                guard let parent: AXUIElement = AXHelpers.getAttribute(node, kAXParentAttribute as String, runtime: ax)
                else { return nil }
                node = parent
            }
            return nil
        }

        func leaveMixer() -> Bool {
            if let saved = beforePopups, inMixer(saved) == false,
               readLogicKeyboardFocus(of: saved, runtime: runtime).readsAsNoEditor {
                _ = AXHelpers.setAttribute(saved, kAXFocusedAttribute as String, kCFBooleanTrue, runtime: ax)
            }
            guard let current = focus(), let inside = inMixer(current),
                  readLogicKeyboardFocus(of: current, runtime: runtime).readsAsNoEditor else { return false }
            if !inside { return true }
            guard let row = AXLogicProElements.allTrackHeaders(runtime: runtime).first else { return false }
            return focusTracksGroup(above: row, app: app, runtime: runtime)
        }

        func stableOutsideFocus() async -> AXUIElement? {
            // Logic can acknowledge Tracks focus and then walk the headers.
            var last: AXUIElement?
            var since = ContinuousClock.now
            return await poll(3, every: timing.poll) { () -> AXUIElement? in
                guard let item = focus() else { last = nil; return nil }
                if last.map({ CFEqual($0, item) }) != true {
                    last = item
                    since = ContinuousClock.now
                    return nil
                }
                guard since.duration(to: ContinuousClock.now) >= .milliseconds(500), inMixer(item) == false,
                      readLogicKeyboardFocus(of: item, runtime: runtime).readsAsNoEditor else { return nil }
                return item
            }
        }

        guard let had = focus(), readLogicKeyboardFocus(of: had, runtime: runtime).readsAsNoEditor else {
            return .editorNotFocused
        }
        if reads() { return nil }
        guard case .success(let old?) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: ax) else { return .fieldNotFound }
        defer {
            if focus().map({ CFEqual($0, had) }) != true {
                _ = AXHelpers.setAttribute(had, kAXFocusedAttribute as String, kCFBooleanTrue, runtime: ax)
            }
        }
        var opened: AXUIElement?
        var detoured = false
        for _ in 0..<2 {
            guard let prior = focus(), readLogicKeyboardFocus(of: prior, runtime: runtime).readsAsNoEditor,
                  let inside = inMixer(prior) else { break }
            if inside {
                guard isCurrent(), !Task.isCancelled else { return .notCurrent }
                guard focus().map({ CFEqual($0, prior) }) == true else { continue }
                detoured = true
                guard leaveMixer() else { continue }
            }
            let outside: AXUIElement?
            if detoured { outside = await stableOutsideFocus() } else { outside = prior }
            guard let outside else { continue }
            guard isCurrent(), !Task.isCancelled else { return .notCurrent }
            guard focus().map({ CFEqual($0, outside) }) == true else { continue }
            let fields = AXHelpers.getChildren(strip, runtime: ax).filter {
                AXHelpers.getRole($0, runtime: ax) == kAXTextFieldRole as String
                    && AXHelpers.getDescription($0, runtime: ax).map { AXLocalePolicy.mixerStripNameField.matches($0, mode: .exact) } == true
            }
            guard fields.count == 1,
                  (AXHelpers.getAttribute(fields[0], kAXValueAttribute as String, runtime: ax) as String?)?.utf8.elementsEqual(old.utf8) == true
            else { return .fieldNotFound }
            _ = AXHelpers.setAttribute(fields[0], kAXFocusedAttribute as String, kCFBooleanTrue, runtime: ax)
            opened = await poll(1.5, every: timing.poll) { () -> AXUIElement? in
                guard let now = focus(), AXHelpers.getRole(now, runtime: ax) == kAXTextFieldRole as String,
                      (AXHelpers.getAttribute(now, kAXValueAttribute as String, runtime: ax) as String?)?.utf8.elementsEqual(old.utf8) == true else { return nil }
                return now
            }
            if opened != nil { break }
        }
        guard let editor = opened else { return .editorNotFocused }
        // A header or Mixer census here can take focus away from the editor.
        guard focus().map({ CFEqual($0, editor) }) == true else { return .editorNotFocused }
        let accepted = AXHelpers.setAttribute(editor, kAXValueAttribute as String, name as CFString, runtime: ax)
        guard focus().map({ CFEqual($0, editor) }) == true else { return .editorNotFocused }
        _ = AXHelpers.performAction(editor, kAXConfirmAction as String, runtime: ax)
        let renamed = await poll(timing.popup, every: timing.poll) {
            focus().map { CFEqual($0, editor) } != true && reads() ? true : nil
        } == true
        if renamed { return nil }
        return accepted ? .notReadBack : .valueRefused
    }
}
