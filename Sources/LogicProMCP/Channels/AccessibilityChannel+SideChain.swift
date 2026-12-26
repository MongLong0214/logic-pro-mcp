@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// `get_side_chain_verified` and `set_side_chain_verified` (#291 R4): the Side Chain pop-up in the header of the
    /// plug-in's window. The pop-up's own text stays on the old source after a choice (LB-158), so the source is the
    /// entry the menu marks, read again from a menu opened anew. A window opened for this is closed again.
    static func sideChain(
        params: [String: String], writing: Bool, runtime: AXLogicProElements.Runtime = .production, timing: MixerPopupTiming = .live
    ) async -> ChannelResult {
        let ax = runtime.ax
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

            // The window: one that is open already, or the slot's own Open. The first press can do nothing on a new project.
            func editor() -> AXLogicProElements.PluginWindowMatch {
                AXLogicProElements.pluginWindowMatch(forTrackName: name, matchingPluginID: observed, matchingObservedPluginName: observed,
                                                     matchingSliderDescription: nil, requiringMatchingSlider: false, runtime: runtime)
            }
            func openWindow() -> AXUIElement? { if case .unique(let window) = editor() { return window } else { return nil } }
            let twins = slots.filter { $0.name == observed }.count > 1
            var window = openWindow()
            let opened = window == nil
            if window != nil, twins {
                return refuse(.duplicatePluginEditorAlreadyOpen, "Two '\(observed)' are on this strip and a window of one is open, so it cannot be told whose it is. Close it first.")
            }
            if window == nil {
                // LB-190: Open can redraw after a swallowed press. Only its
                // button may change. Never press a cached button on retry.
                for attempt in 0..<2 where window == nil {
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
                    _ = AXHelpers.performAction(target, kAXPressAction as String, runtime: ax)
                    window = await poll(1.5, every: timing.poll) { openWindow() }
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

            func popUp() -> AXUIElement? {
                let found = AXHelpers.getChildren(window, runtime: ax).filter {
                    AXHelpers.getRole($0, runtime: ax) == kAXPopUpButtonRole as String
                        && (AXHelpers.getAttribute($0, kAXHelpAttribute as String, runtime: ax) as String?).map {
                            AXLocalePolicy.sideChainPopupHelp.containsAny(in: $0) } == true
                }
                return found.count == 1 ? found[0] : nil
            }
            guard await poll(1, every: timing.poll, { popUp() }) != nil else {
                return await done(refuse(.paramControlNotFound, "'\(observed)' shows no Side Chain pop-up in its window: this plug-in has none, or its header is hidden. Nothing was changed."))
            }
            func menu() async -> (popup: MixerPopup, entries: [SideChainSource.Entry], items: [AXUIElement])? {
                guard let control = popUp(), let popup = await MixerPopup.open(control, in: [control, window], timing: timing, runtime: ax) else { return nil }
                guard let read = sideChainEntries(in: popup.menu, runtime: ax) else {
                    _ = await popup.close(timing: timing, runtime: ax)
                    return nil
                }
                return (popup, read.map(\.0), read.map(\.1))
            }
            guard let first = await menu() else {
                return await done(refuse(.readbackUnavailable, "The Side Chain pop-up opened no menu that reads whole. Nothing was changed."))
            }
            guard let before = SideChainSource.current(in: first.entries) else {
                _ = await first.popup.close(timing: timing, runtime: ax)
                return await done(refuse(.readbackUnavailable, "The Side Chain menu marks no single source. Nothing was changed."))
            }
            extras["before"] = before.source?.json ?? ["title": before.title]
            extras["verify_source"] = "ax_side_chain_menu_checkmark"
            guard writing, let wanted else {
                _ = await first.popup.close(timing: timing, runtime: ax)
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
            if let expected, before.source != expected { return await leave(.staleSnapshot, "The side chain does not stand at expected_current.") }
            if before.source == wanted {
                _ = await first.popup.close(timing: timing, runtime: ax)
                extras.merge(["changed": false, "after": wanted.json]) { $1 }
                return await done(.success(HonestContract.encodeStateA(extras: extras)))
            }
            guard chosen.count == 1 else {
                return await leave(chosen.isEmpty ? .elementNotFound : .ambiguousTargetName, chosen.isEmpty
                    ? "Logic does not offer this source here. It lists a bus only once a strip uses it." : "Logic offers \(chosen.count) sources of that name.")
            }
            guard CFEqual(openWindow() ?? mixer, window), auxStopped(runtime), !Task.isCancelled,
                  AXHelpers.getAttribute(first.items[chosen[0]], kAXEnabledAttribute as String, runtime: ax) as Bool? == true else {
                return await leave(.staleSnapshot, "The window changed while its menu was open.")
            }
            extras["write_attempted"] = true
            _ = AXHelpers.performAction(first.items[chosen[0]], kAXPressAction as String, runtime: ax)
            _ = await first.popup.close(chosen: true, timing: timing, runtime: ax)
            guard let second = await menu(), let after = SideChainSource.current(in: second.entries) else {
                extras["hint"] = "The source was chosen, but the menu did not read again."
                return await done(.success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)))
            }
            _ = await second.popup.close(timing: timing, runtime: ax)
            extras.merge(["after": after.source?.json ?? ["title": after.title], "changed": after.title != before.title]) { $1 }
            guard after.source == wanted else {
                extras["hint"] = "The source was chosen, but the menu marks another one."
                return await done(.success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras)))
            }
            if let source = before.source {
                extras["inverse"] = ["tool": "logic_mixer", "command": "set_side_chain_verified",
                    "params": ["slot": slotIndex, "plugin_name": plugin, "source": source.json, "expected_current": wanted.json] as [String: Any]]
            }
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
            if let submenu = inside.first(where: { AXHelpers.getRole($0, runtime: runtime) == kAXMenuRole as String }) {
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
