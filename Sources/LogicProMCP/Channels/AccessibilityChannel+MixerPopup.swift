@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// How long a pop-up, a strip and a dialog of Logic may take. Tests shorten it.
    struct MixerPopupTiming: Sendable {
        var popup = 3.0, landing = 6.0, poll = 0.05
        static let live = MixerPopupTiming()
    }

    /// Looks until `read` answers or `seconds` are over. The first look is immediate.
    static func poll<T>(_ seconds: Double, every step: Double, _ read: () -> T?) async -> T? {
        let deadline = ContinuousClock.now + .seconds(seconds)
        var last = seconds <= 0
        repeat {
            if let found = read() { return found }
            guard !last, !Task.isCancelled else { return nil }
            if ContinuousClock.now < deadline { try? await Task.sleep(for: .seconds(step)) }
            last = ContinuousClock.now >= deadline
        } while !Task.isCancelled
        return nil
    }

    /// One pop-up menu of Logic, opened by AXPress on the control it belongs to and closed on the menu itself.
    /// AXCancel on the control, or an Escape while the menu still opens, can leave Logic in a menu session in which it
    /// answers nobody (LB-155). So Escape comes last, to a menu that is open and took AXCancel without closing.
    struct MixerPopup {
        let menu: AXUIElement
        let hosts: [AXUIElement]

        /// Logic hangs the menu under an ancestor of the control, for a slot under the Mixer (LB-85).
        /// The same menu can be a child of two of them.
        static func menus(in hosts: [AXUIElement], runtime: AXHelpers.Runtime) -> [AXUIElement] {
            observedMenus(in: hosts, runtime: runtime) ?? []
        }

        private static func observedMenus(in hosts: [AXUIElement], runtime: AXHelpers.Runtime) -> [AXUIElement]? {
            var found: [AXUIElement] = []
            for host in hosts {
                let children: [AXUIElement]
                switch AXHelpers.childrenResult(host, runtime: runtime) {
                case .success(let elements): children = elements
                case .failure(let error) where error.isDefinitiveAbsence: continue
                case .failure: return nil
                }
                for child in children {
                    guard let role = AXHelpers.getRole(child, runtime: runtime) else { return nil }
                    if role == kAXMenuRole as String && !found.contains(where: { CFEqual($0, child) }) {
                        found.append(child)
                    }
                }
            }
            return found
        }

        static func open(_ control: AXUIElement, in hosts: [AXUIElement], timing: MixerPopupTiming, runtime: AXHelpers.Runtime,
                         action: String = kAXPressAction as String) async -> MixerPopup? {
            guard observedMenus(in: hosts, runtime: runtime)?.isEmpty == true else { return nil }
            if !runtime.popupWindowsClear(control) {
                guard await AccessibilityChannel.poll(timing.popup, every: timing.poll, {
                    runtime.popupWindowsClear(control) ? true : nil
                }) == true, observedMenus(in: hosts, runtime: runtime)?.isEmpty == true else { return nil }
            }
            guard !Task.isCancelled else { return nil }
            // Answers -25204 although the menu opens; the menu is looked for, not the answer.
            if action == kAXPressAction as String { _ = AXHelpers.pressOpeningMenu(control, runtime: runtime) }
            else { _ = AXHelpers.performAction(control, action, runtime: runtime) }
            let found: AXUIElement? = await AccessibilityChannel.poll(timing.popup, every: timing.poll) {
                guard let open = observedMenus(in: hosts, runtime: runtime), open.count == 1 else { return nil }
                return open[0]
            }
            return found.map { MixerPopup(menu: $0, hosts: hosts) }
        }

        func isOpen(runtime: AXHelpers.Runtime) -> Bool {
            MixerPopup.menus(in: hosts, runtime: runtime).contains { CFEqual($0, menu) }
        }

        /// True when the menu is gone: by itself after a choice, by AXCancel, or by Escape where AXCancel does nothing
        /// (reported on macOS 27.2.1, 2026-12-29, #2048). The cleanup after the command sent the same Escape, too late for it.
        func close(chosen: Bool = false, timing: MixerPopupTiming, runtime: AXHelpers.Runtime) async -> Bool {
            guard let owner = hosts.first else { return false }
            // A replacement menu is neither the original cancel target nor proof of closure.
            func released() -> Bool? {
                guard MixerPopup.observedMenus(in: hosts, runtime: runtime)?.isEmpty == true,
                      runtime.popupWindowsClear(owner) else { return nil }
                return true
            }
            if chosen, await AccessibilityChannel.poll(1, every: timing.poll, released) == true { return true }
            func shown() -> [AXUIElement]? { MixerPopup.observedMenus(in: hosts, runtime: runtime) }
            let cancelled = shown().map { $0.count == 1 && CFEqual($0[0], menu) } == true
            if cancelled { _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: runtime) }
            if await AccessibilityChannel.poll(cancelled ? min(1, timing.popup) : timing.popup, every: timing.poll, released) == true {
                return true
            }
            // The window can outlive the menu's element. Another menu in its place is not ours to close.
            guard cancelled, !Task.isCancelled, shown()?.allSatisfy({ CFEqual($0, menu) }) == true else { return false }
            runtime.escapePopup(owner)
            return await AccessibilityChannel.poll(timing.popup, every: timing.poll, released) == true
        }
    }

    /// A missing area proves hidden only when the window could be searched completely.
    static func mixerVisibility(in window: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool? {
        switch AXLogicProElements.mixerAreaLookup(in: window, runtime: runtime, requiresCompleteAbsence: true) {
        case .found: return true
        case .notFound: return false
        case .childrenUnread: return nil
        }
    }

    /// The Mixer shown when it was hidden, by the control bar's own button, and the way back.
    struct ShownMixer: @unchecked Sendable {
        let mixer: AXUIElement
        /// The button that showed it; nil when it was in view already.
        private let box: AXUIElement?

        static func show(runtime: AXLogicProElements.Runtime, timing: MixerPopupTiming,
                         onFailure: (Bool) -> Void = { _ in }) async -> ShownMixer? {
            if let mixer = AXLogicProElements.mixerAreaLookup(runtime: runtime).mixer { return .init(mixer: mixer, box: nil) }
            guard let box = paneBox(.mixer, runtime: runtime), isOn(box, runtime: runtime) == false else { return nil }
            guard reachPane(box, to: true, runtime: runtime)?.reached == true else {
                onFailure(hide(box, runtime: runtime))
                return nil
            }
            // The strips come after the button; the same count twice is a Mixer that has been drawn.
            var last: Int?
            let drawn = await poll(timing.popup, every: timing.poll) { () -> AXUIElement? in
                guard let mixer = AXLogicProElements.mixerAreaLookup(runtime: runtime).mixer,
                      let read = AXLogicProElements.stripEnumeration(in: mixer, runtime: runtime.ax),
                      read.unreadableChildren == 0, !read.strips.isEmpty else { return nil }
                defer { last = read.strips.count }
                return last == read.strips.count ? mixer : nil
            }
            guard let drawn else {
                onFailure(hide(box, runtime: runtime))
                return nil
            }
            return .init(mixer: drawn, box: box)
        }

        func restore(runtime: AXLogicProElements.Runtime) -> Bool {
            guard let box else { return AXLogicProElements.mixerAreaLookup(runtime: runtime).mixer != nil }
            return Self.hide(box, runtime: runtime)
        }

        private static func hide(_ box: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
            guard let window = AXLogicProElements.mainWindow(runtime: runtime),
                  reachPane(box, to: false, runtime: runtime)?.reached == true else { return false }
            return ReadbackPoll.until(bound: 2_000_000, step: 100_000, confirm: false) {
                mixerVisibility(in: window, runtime: runtime) == false
            }
        }
    }

    /// Which strips the Mixer shows: Single, Tracks or All, and the eight channel types. A wide Mixer has a button for
    /// each; a narrow one, as beside an open Browser, has one menu button with the same modes and filters (LB-162).
    struct MixerView: @unchecked Sendable {
        struct State: Equatable, Sendable {
            let mode: String
            let types: [String: Bool]
        }
        static let modes: [(key: String, label: AXLocalePolicy.LabelSet)] = [
            ("single", AXLocalePolicy.mixerPresentationSingle), ("tracks", AXLocalePolicy.mixerPresentationTracks),
            ("all", AXLocalePolicy.mixerPresentationAll),
        ]
        static let types: [(key: String, label: AXLocalePolicy.LabelSet)] = [
            ("audio", AXLocalePolicy.mixerTypeFilterAudio), ("instrument", AXLocalePolicy.mixerTypeFilterInstrument),
            ("aux", AXLocalePolicy.mixerTypeFilterAux), ("bus", AXLocalePolicy.mixerTypeFilterBus),
            ("input", AXLocalePolicy.mixerTypeFilterInput), ("output", AXLocalePolicy.mixerTypeFilterOutput),
            ("master_vca", AXLocalePolicy.mixerTypeFilterMasterVCA), ("midi", AXLocalePolicy.mixerTypeFilterMIDI),
        ]

        let runtime: AXLogicProElements.Runtime
        let timing: MixerPopupTiming
        let window: AXUIElement
        private var ax: AXHelpers.Runtime { runtime.ax }

        func binding() -> AXLogicProElements.MixerAreaBinding? {
            guard case .found(let front) = AXLogicProElements.arrangeWindowRead(runtime: runtime), CFEqual(front, window) else { return nil }
            return try? AXLogicProElements.mixerPopulationAreaLookup(in: window, runtime: runtime).binding
        }

        // LB-189: mode radios can remain visible after the filters fold into a menu.
        private func buttons(_ binding: AXLogicProElements.MixerAreaBinding) -> (mode: String, complete: State?, elements: [AXUIElement])? {
            guard let read = try? AXLogicProElements.mixerPresentationRead(binding: binding, runtime: ax, checking: {}),
                  let mode = read.presentation.mode else { return nil }
            let types = read.presentation.typeFilters.compactMapValues { $0 }
            // MixerPresentation starts with eight nil values, even with no boxes.
            if types.isEmpty && !read.elements.contains(where: {
                AXHelpers.getRole($0, runtime: ax) == kAXCheckBoxRole as String
            }) { return (mode, nil, read.elements) }
            guard types.count == MixerView.types.count else { return nil }
            return (mode, State(mode: mode, types: types), read.elements)
        }

        /// The menu button of a narrow Mixer: the only one in the toolbar itself, and it has no name.
        private func foldedButton(_ binding: AXLogicProElements.MixerAreaBinding) -> (button: AXUIElement, hosts: [AXUIElement])? {
            guard let pane = binding.owners.last else { return nil }
            let bars = AXHelpers.getChildren(pane, runtime: ax).filter {
                AXHelpers.getRole($0, runtime: ax) == kAXGroupRole as String
                    && AXLocalePolicy.mixerNamedElement.containsNormalized(AXHelpers.getDescription($0, runtime: ax))
            }
            guard bars.count == 1 else { return nil }
            let found = AXHelpers.getChildren(bars[0], runtime: ax).filter {
                AXHelpers.getRole($0, runtime: ax) == kAXMenuButtonRole as String
                    && (AXHelpers.getDescription($0, runtime: ax) ?? "").isEmpty && (AXHelpers.getTitle($0, runtime: ax) ?? "").isEmpty
            }
            return found.count == 1 ? (found[0], [found[0], bars[0], pane, binding.mixer]) : nil
        }

        /// Every type must occur once. Modes come from the radios or a complete
        /// marked mode group. If both are present they must agree.
        private static func read(_ menu: AXUIElement, visibleMode: String?, ax: AXHelpers.Runtime) -> (state: State, items: [String: AXUIElement])? {
            guard let children = AXLogicProElements.childrenIfRead(menu, runtime: ax) else { return nil }
            var items: [String: AXUIElement] = [:], on: Set<String> = []
            for item in children where !(AXHelpers.getTitle(item, runtime: ax) ?? "").isEmpty {
                let keys = (MixerView.modes + MixerView.types).filter { $0.label.containsNormalized(AXHelpers.getTitle(item, runtime: ax)) }
                // The narrower the toolbar, the more it folds into this menu, the strip width too (13.0.1, 15 rows).
                // Such a row says nothing about modes and types; the complete set of those proves the menu.
                if keys.isEmpty { continue }
                guard keys.count == 1, items[keys[0].key] == nil else { return nil }
                items[keys[0].key] = item
                // A failed mark read is not evidence that the filter was off.
                let mark: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    item, "AXMenuItemMarkChar", runtime: ax
                )
                switch mark {
                case .success(let value):
                    if value?.isEmpty == false { on.insert(keys[0].key) }
                case .failure(let error) where error.isDefinitiveAbsence: break
                case .failure: return nil
                }
            }
            guard MixerView.types.allSatisfy({ items[$0.key] != nil }) else { return nil }
            let mode: String
            if items.count == MixerView.types.count, let visibleMode {
                mode = visibleMode
            } else {
                let selected = MixerView.modes.map(\.key).filter(on.contains)
                guard items.count == MixerView.modes.count + MixerView.types.count,
                      selected.count == 1, visibleMode == nil || visibleMode == selected[0] else { return nil }
                mode = selected[0]
            }
            return (State(mode: mode, types: Dictionary(uniqueKeysWithValues: MixerView.types.map { ($0.key, on.contains($0.key)) })), items)
        }

        // The selection ladder is synchronous. A failed AX read never proves
        // absence, including during dismissal of an already owned menu.
        static func selectionState(button: AXUIElement, hosts: [AXUIElement], visibleMode: String?,
                                   ax: AXHelpers.Runtime) -> State? {
            func menus() -> [AXUIElement]? {
                var found: [AXUIElement] = []
                for host in hosts {
                    guard case .success(let children) = AXHelpers.childrenResult(host, runtime: ax) else { return nil }
                    for child in children {
                        guard case .success(let role?) = AXHelpers.getAttributeResult(child, kAXRoleAttribute,
                            runtime: ax) as Result<String?, AXHelpers.AXStatusError> else { return nil }
                        if role == kAXMenuRole as String && !found.contains(where: { CFEqual($0, child) }) {
                            found.append(child)
                        }
                    }
                }
                return found
            }
            // A menu of the command before can still be closing.
            guard ReadbackPoll.until(bound: 600_000, step: 20_000, confirm: false, check: { menus()?.isEmpty == true }) else {
                Log.info("Folded Mixer menu not opened: another menu is open or unread", subsystem: "ax")
                return nil
            }
            guard !AXHelpers.controlLookupStopped,
                  OperationTraceContext.canPrepareMenu, OperationTraceContext.admitPhysicalEffect() else { return nil }
            OperationTraceContext.current?.reserveMenuCleanup?()
            _ = ax.performAction(button, kAXPressAction as String)
            let observed: State? = OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                var owned: AXUIElement?
                func arrived() -> Bool {
                    guard let found = menus(), found.count == 1 else { return false }
                    owned = found[0]
                    return true
                }
                let timely = ReadbackPoll.until(bound: 800_000, step: 20_000, confirm: false, check: arrived)
                // A late popup still belongs to this press. Only dismiss it.
                guard timely || ReadbackPoll.until(bound: 2_200_000, step: 20_000, confirm: false, check: arrived),
                      let menu = owned else { return nil }
                var state: State?
                // The menu can be there before its rows are (13.0.1, second Browser load in a row).
                if timely {
                    _ = ReadbackPoll.until(bound: 400_000, step: 20_000, confirm: false) {
                        state = read(menu, visibleMode: visibleMode, ax: ax)?.state
                        return state != nil
                    }
                }
                if state == nil {
                    let known = AXHelpers.getChildren(menu, runtime: ax).map { item in
                        let title = AXHelpers.getTitle(item, runtime: ax) ?? ""
                        return title.isEmpty ? "-" : (MixerView.modes + MixerView.types).filter { $0.label.containsNormalized(title) }
                            .map(\.key).joined(separator: "+")
                    }
                    Log.info("Folded Mixer menu not read: timely=\(timely) mode=\(visibleMode ?? "none") rows=\(known)", subsystem: "ax")
                }
                // No new forward effect is admitted here. Cancel only the exact
                // menu acquired above, even after the mutation deadline.
                guard OperationTraceContext.current?.ownsGate() != false else { return nil }
                _ = ax.performAction(menu, kAXCancelAction as String)
                guard ReadbackPoll.until(bound: 800_000, step: 20_000, check: { menus()?.isEmpty == true })
                else { return nil }
                return state
            }
            guard OperationTraceContext.canPrepareMenu, !AXHelpers.controlLookupStopped else { return nil }
            return observed
        }

        func state() async -> State? {
            guard let binding = binding() else { return nil }
            let visible = buttons(binding)
            if let complete = visible?.complete { return complete }
            guard let folded = foldedButton(binding),
                  let popup = await MixerPopup.open(folded.button, in: folded.hosts, timing: timing, runtime: ax) else {
                Log.info("Mixer view unavailable: mode=\(visible?.mode ?? "unread") filter menu unavailable", subsystem: "ax")
                return nil
            }
            let state = Self.read(popup.menu, visibleMode: visible?.mode, ax: ax)?.state
            if state == nil {
                let rows = AXHelpers.getChildren(popup.menu, runtime: ax).map { item in
                    let title = AXHelpers.getTitle(item, runtime: ax)
                    return (MixerView.modes + MixerView.types).first { $0.label.containsNormalized(title) }?.key ?? "other"
                }
                Log.info("Mixer view unavailable: mode=\(visible?.mode ?? "unread") menu=\(rows)", subsystem: "ax")
            }
            guard await popup.close(timing: timing, runtime: ax) else { return nil }
            if let visible {
                guard let current = self.binding(), CFEqual(current.mixer, binding.mixer),
                      buttons(current)?.mode == visible.mode else { return nil }
            }
            return state
        }

        /// Presses one entry, a mode to choose it or a type to turn it over, and waits until it shows.
        func press(_ key: String, restoring: Bool) async -> State? {
            guard let binding = binding(), let label = (MixerView.modes + MixerView.types).first(where: { $0.key == key })?.label else { return nil }
            let isMode = MixerView.modes.contains { $0.key == key }
            func took(_ now: State, _ old: State) -> Bool { isMode ? now.mode == key : now.types[key] != old.types[key] }
            let visible = buttons(binding)
            if let wide = visible, isMode || wide.complete != nil {
                let role = isMode ? kAXRadioButtonRole as String : kAXCheckBoxRole as String
                let found = wide.elements.filter { AXHelpers.getRole($0, runtime: ax) == role
                    && label.containsNormalized(AXHelpers.getDescription($0, runtime: ax)) }
                guard found.count == 1, restoring || OperationTraceContext.canPrepareMenu else { return nil }
                _ = AXHelpers.performAction(found[0], kAXPressAction as String, runtime: ax)
                if wide.complete == nil {
                    guard await poll(timing.popup, every: timing.poll, {
                        self.binding().flatMap { self.buttons($0) }?.mode == key ? true : nil
                    }) == true, let now = await state(), now.mode == key else { return nil }
                    return now
                }
                guard let old = wide.complete else { return nil }
                return await poll(timing.popup, every: timing.poll) {
                    self.binding().flatMap { self.buttons($0)?.complete }.flatMap { took($0, old) ? $0 : nil }
                }
            }
            guard let folded = foldedButton(binding),
                  let popup = await MixerPopup.open(folded.button, in: folded.hosts, timing: timing, runtime: ax) else { return nil }
            guard let (old, items) = Self.read(popup.menu, visibleMode: visible?.mode, ax: ax), let item = items[key],
                  restoring || OperationTraceContext.canPrepareMenu else {
                _ = await popup.close(timing: timing, runtime: ax)
                return nil
            }
            _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: ax)
            guard await popup.close(chosen: true, timing: timing, runtime: ax), let now = await state(), took(now, old) else { return nil }
            return now
        }

        /// Puts the view into `target`; true when it reads so.
        func reach(_ target: State, restoring: Bool = false) async -> Bool {
            guard var now = await state() else { return false }
            for _ in 0...MixerView.types.count {
                guard now != target else { return true }
                let key = now.mode != target.mode ? target.mode
                    : MixerView.types.map(\.key).first { now.types[$0] != target.types[$0] }
                guard let key, let next = await press(key, restoring: restoring) else { return false }
                now = next
            }
            return now == target
        }
    }

    // Create can leave the main strip and all members selected, including strips
    // whose input has not painted. Hold both native selections without replaying them.
    struct StackSelection: @unchecked Sendable {
        let rail: ToggleSelection
        let mixer: AXUIElement
        let strips: [AXUIElement]
        let selected: [AXUIElement]

        init?(mixer: AXUIElement, runtime: AXLogicProElements.Runtime) {
            guard let rail = ToggleSelection(runtime: runtime), rail.selected.contains(true),
                  let selected: [AXUIElement] = AXHelpers.getAttribute(mixer, kAXSelectedChildrenAttribute as String,
                    runtime: runtime.ax), !selected.isEmpty,
                  let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips,
                  selected.indices.allSatisfy({ i in
                      guard !selected[..<i].contains(where: { CFEqual($0, selected[i]) }),
                            strips.filter({ CFEqual($0, selected[i]) }).count == 1,
                            let parent: AXUIElement = AXHelpers.getAttribute(selected[i], kAXParentAttribute as String,
                                runtime: runtime.ax) else { return false }
                      return CFEqual(parent, mixer)
                  }) else { return nil }
            self.rail = rail
            self.mixer = mixer
            self.strips = strips
            self.selected = selected
        }

        // The scroll scope separately renews the complete rail and strip populations.
        func selectionsMatch(_ runtime: AXLogicProElements.Runtime) -> Bool {
            guard let live: [AXUIElement] = AXHelpers.getAttribute(mixer, kAXSelectedChildrenAttribute as String,
                runtime: runtime.ax), selected.elementsEqual(live, by: { CFEqual($0, $1) }) else { return false }
            return rail.headers.indices.allSatisfy {
                AXValueExtractors.extractSelectedState(rail.headers[$0], runtime: runtime.ax) == rail.selected[$0]
            }
        }

        func held(in current: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
            guard CFEqual(mixer, current), let live = StackSelection(mixer: current, runtime: runtime) else { return false }
            return CFEqual(rail.rail, live.rail.rail) && rail.selected == live.rail.selected
                && rail.headers.elementsEqual(live.rail.headers, by: { CFEqual($0, $1) })
                && strips.elementsEqual(live.strips, by: { CFEqual($0, $1) })
                && selected.elementsEqual(live.selected, by: { CFEqual($0, $1) })
        }
    }

    /// The Mixer with every strip in view, and the way back. All view and every channel type are needed before
    /// anything can be said about a bus nobody uses: a strip left out could be the one that uses it.
    struct WholeMixer: @unchecked Sendable {
        let window: AXUIElement
        let mixer: AXUIElement
        /// The pane that holds the strips, the view buttons and the Mixer's own menus.
        let pane: AXUIElement
        private let view: MixerView
        private let selection: [SelectedStrip]?
        let divergent: Bool
        let regions: ControlSelection.RegionLoan
        func borrowingSelection() { regions.capture(view.runtime) }

        private struct SelectedStrip: Sendable {
            let name: String
            let input: AXLogicProElements.InputSlotReading
            let identifier: String?

            init?(_ strip: AXUIElement, runtime: AXHelpers.Runtime) {
                guard case .success(let name?) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: runtime) else { return nil }
                self.name = name
                // A strip that was never in view names no input yet. Its name and identifier still say which one it is.
                input = AXLogicProElements.inputSlotReading(in: strip, runtime: runtime)
                identifier = AXHelpers.getIdentifier(strip, runtime: runtime)
            }
        }

        // A mode or topology change may retire the area and its menu hosts too.
        func rebound() -> WholeMixer? {
            guard let binding = view.binding(), let pane = binding.owners.last else { return nil }
            return WholeMixer(window: window, mixer: binding.mixer, pane: pane, view: view, selection: selection,
                              divergent: divergent, regions: regions)
        }

        var canRestoreSelection: Bool { selection != nil }

        static func withView(runtime: AXLogicProElements.Runtime, timing: MixerPopupTiming, stackRead: Bool = false,
                             refusing: (String, Bool) -> ChannelResult,
                             body: (WholeMixer) async -> ChannelResult) async -> ChannelResult {
            var setupRestored = false
            guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                  let shown = await ShownMixer.show(runtime: runtime, timing: timing, onFailure: { setupRestored = $0 }) else {
                return refusing("The Mixer could not be shown or read.", setupRestored)
            }
            let view = MixerView(runtime: runtime, timing: timing, window: window)
            guard let before = await view.state(), let binding = view.binding(),
                  CFEqual(binding.mixer, shown.mixer), let pane = binding.owners.last else {
                _ = shown.restore(runtime: runtime)
                return refusing("The Mixer's original view did not read.", false)
            }
            let rail = ToggleSelection(runtime: runtime)
            let document = try? AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime).get()
            let selected: [AXUIElement]? = AXHelpers.getAttribute(binding.mixer, kAXSelectedChildrenAttribute as String, runtime: runtime.ax)
            let saved = selected?.compactMap { SelectedStrip($0, runtime: runtime.ax) }
            let heldStack = stackRead && saved?.count != selected?.count
                ? StackSelection(mixer: binding.mixer, runtime: runtime) : nil
            if let heldStack, let selected, !heldStack.selected.elementsEqual(selected, by: { CFEqual($0, $1) }) {
                _ = shown.restore(runtime: runtime)
                return refusing("The Mixer selection changed.", false)
            }
            // Replaying a divergent Undo group would add tracks to the rail.
            // Capture both sides before All view can replace the AX objects.
            let selectedNames = rail.map { state in
                state.headers.indices.filter { state.selected[$0] }.compactMap {
                    try? AXValueExtractors.extractTrackNameResult(from: state.headers[$0], runtime: runtime.ax).get()
                }
            } ?? []
            let stripNames = saved?.map(\.name) ?? []
            let divergent = stripNames.count > 1 && (selectedNames.count != stripNames.count ||
                Set(stripNames).count != stripNames.count || Set(selectedNames) != Set(stripNames))
            let whole = WholeMixer(window: window, mixer: binding.mixer, pane: pane, view: view,
                                   selection: saved?.count == selected?.count ? saved : nil,
                                   divergent: divergent, regions: ControlSelection.RegionLoan())
            let all = MixerView.State(mode: "all", types: Dictionary(uniqueKeysWithValues: MixerView.types.map { ($0.key, true) }))
            // Even a failed transition may already have changed the mode or some filters.
            let result: ChannelResult
            if await view.reach(all), let current = whole.rebound(), !Task.isCancelled {
                result = await body(current)
            } else {
                result = refusing("The Mixer did not show all strips.", false)
            }
            let answer = SagaWire.jsonObject(result.message) as? [String: Any]
            let deletedBus: Int? = answer?["aux_removed"] as? Bool == true ? (answer?["bus"] as? Int) : nil
            let preview = AuxBus.execution?.claim == nil
            let restored = await OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                await Task {
                    if !(await view.reach(before, restoring: true)) { _ = await view.reach(before, restoring: true) }
                    let selected: Bool
                    if let heldStack, let current = view.binding() {
                        selected = heldStack.held(in: current.mixer, runtime: runtime)
                    } else {
                        selected = await whole.restoreSelection(deletedBus: deletedBus, allowWrite: !preview && !divergent,
                                                                rail: rail, document: document)
                    }
                    let both = selected && (rail.map { original in
                        ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
                            original.current(on: original.rail, runtime: runtime) == original.selected
                        }
                    } ?? false)
                    let regions = whole.regions.finish()
                    let verified = await view.state() == before
                    let visibility = shown.restore(runtime: runtime)
                    let mixerOK = selected && regions["mixer_selection_restored"] != false
                    return ["selection_restored": both, "mixer_view_restored": verified && mixerOK && visibility,
                            "mixer_filters_restored": verified, "mixer_selection_restored": mixerOK,
                            "mixer_visibility_restored": visibility].merging(regions) { _, final in final }
                }.value
            }
            return mergingInventoryExtras(restored, into: result)
        }

        // Never turn an expired AX handle into an instruction to clear the selection.
        private func restoreSelection(deletedBus: Int?, allowWrite: Bool, rail: ToggleSelection?,
                                      document: String?) async -> Bool {
            guard let selection else { return false }
            let ax = view.runtime.ax
            var attempted = false
            var acknowledged = false
            return await poll(view.timing.popup, every: view.timing.poll) { () -> Bool? in
                guard let current = rebound(), let live = current.strips(runtime: ax),
                      let now: [AXUIElement] = AXHelpers.getAttribute(current.mixer, kAXSelectedChildrenAttribute as String, runtime: ax) else { return nil }
                var wanted: [AXUIElement] = []
                for old in selection {
                    if let deletedBus, busNumber(feeding: old.input) == deletedBus { continue }
                    let matches = live.filter { strip in
                        guard let fresh = SelectedStrip(strip, runtime: ax) else { return false }
                        // A strip that was never in view shows no input slot until the Mixer has scrolled to it (LB-204).
                        return fresh.name == old.name && fresh.identifier == old.identifier
                            && (old.input == .noSlot || old.input == .unreadable || fresh.input == old.input)
                    }
                    guard matches.count == 1, !wanted.contains(where: { CFEqual($0, matches[0]) }) else { return nil }
                    wanted.append(matches[0])
                }
                if now.count == wanted.count && wanted.allSatisfy({ item in now.contains { CFEqual(item, $0) } }) {
                    // Only our own inverse can authorize a second step. The
                    // caller verifies the original rail independently as well.
                    if acknowledged, wanted.count == 1, let rail, let document,
                       let row = rail.selected.firstIndex(of: true), rail.selected.lastIndex(of: true) == row,
                       let states = rail.current(runtime: view.runtime), states != rail.selected,
                       let pair = ControlSelection.Pairing(view.runtime, row),
                       pair.mixer.document == document, CFEqual(pair.mixer.window, window), CFEqual(pair.mixer.owner, current.mixer),
                       CFEqual(pair.rail.rail, rail.rail), pair.rail.selected == states,
                       rail.headers.elementsEqual(pair.rail.headers, by: { CFEqual($0, $1) }),
                       pair.start.strips.count == 1, CFEqual(pair.mixer.strips[pair.start.strips[0]], wanted[0]) {
                        _ = pair.restoreSharedHeader(row)
                        guard let end = pair.sample() else { return false }
                        return end.0.strips == pair.start.strips
                    }
                    return true
                }
                // After a scroll or a change of the view Logic names the selected strips a moment later.
                guard allowWrite else { return nil }
                if !attempted {
                    attempted = true
                    acknowledged = AXHelpers.setAttribute(current.mixer, kAXSelectedChildrenAttribute as String, wanted as CFArray, runtime: ax)
                }
                return nil
            } == true
        }

        /// Every strip, or nil when one child did not say what it is.
        func strips(runtime: AXHelpers.Runtime) -> [AXUIElement]? {
            guard let binding = view.binding(), let read = AXLogicProElements.stripEnumeration(in: binding.mixer, runtime: runtime), read.unreadableChildren == 0 else { return nil }
            return read.strips
        }

        func routing(runtime: AXHelpers.Runtime) -> [AuxBus.Strip]? {
            guard let routes = strips(runtime: runtime)?.map({ AccessibilityChannel.routing(of: $0, runtime: runtime) }),
                  AuxBus.uniformRows(routes) else { return nil }
            return routes
        }
    }

    static func routing(of strip: AXUIElement, runtime: AXHelpers.Runtime) -> AuxBus.Strip {
        let name = try? AXPluginInstanceIdentity.stripNameResult(strip, runtime: runtime).get()
        let sends = sendEvidence(of: strip, runtime: runtime)
        return AuxBus.Strip(name: name, input: AXLogicProElements.inputSlotReading(in: strip, runtime: runtime),
                            output: AXLogicProElements.outputSlotReading(in: strip, runtime: runtime),
                            sends: sends?.slots, knobs: sends?.clusters ?? [], identifier: AXHelpers.getIdentifier(strip, runtime: runtime))
    }
}
