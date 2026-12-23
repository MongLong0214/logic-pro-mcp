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
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if let found = read() { return found }
            guard Date() < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .seconds(step))
        }
    }

    /// One pop-up menu of Logic, opened by AXPress on the control it belongs to and closed on the menu itself.
    /// AXCancel on the control, or an Escape, can leave Logic in a menu session in which it answers nobody (LB-155).
    struct MixerPopup {
        let menu: AXUIElement
        let hosts: [AXUIElement]

        /// Logic hangs the menu under an ancestor of the control, for a slot under the Mixer (LB-85).
        /// The same menu can be a child of two of them.
        static func menus(in hosts: [AXUIElement], runtime: AXHelpers.Runtime) -> [AXUIElement] {
            var found: [AXUIElement] = []
            for host in hosts {
                for child in AXHelpers.getChildren(host, runtime: runtime)
                where AXHelpers.getRole(child, runtime: runtime) == kAXMenuRole as String && !found.contains(where: { CFEqual($0, child) }) {
                    found.append(child)
                }
            }
            return found
        }

        static func open(_ control: AXUIElement, in hosts: [AXUIElement], timing: MixerPopupTiming, runtime: AXHelpers.Runtime,
                         action: String = kAXPressAction as String) async -> MixerPopup? {
            guard menus(in: hosts, runtime: runtime).isEmpty else { return nil }
            // Answers -25204 although the menu opens; the menu is looked for, not the answer.
            _ = AXHelpers.performAction(control, action, runtime: runtime)
            let found = await AccessibilityChannel.poll(timing.popup, every: timing.poll) {
                let open = menus(in: hosts, runtime: runtime)
                return open.count == 1 ? open[0] : nil
            }
            return found.map { MixerPopup(menu: $0, hosts: hosts) }
        }

        func isOpen(runtime: AXHelpers.Runtime) -> Bool {
            MixerPopup.menus(in: hosts, runtime: runtime).contains { CFEqual($0, menu) }
        }

        /// True when the menu is gone, by itself after a choice or by AXCancel.
        func close(chosen: Bool = false, timing: MixerPopupTiming, runtime: AXHelpers.Runtime) async -> Bool {
            if chosen, await AccessibilityChannel.poll(1, every: timing.poll, { isOpen(runtime: runtime) ? nil : true }) == true { return true }
            guard isOpen(runtime: runtime) else { return true }
            _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: runtime)
            return await AccessibilityChannel.poll(timing.popup, every: timing.poll, { isOpen(runtime: runtime) ? nil : true }) == true
        }
    }

    /// The Mixer with every strip in view, and the way back. All view and every type filter are needed before
    /// anything can be said about a bus nobody uses: a strip left out could be the one that uses it.
    struct WholeMixer {
        let window: AXUIElement
        let mixer: AXUIElement
        /// The pane that holds the strips, the view buttons and the Mixer's own menus.
        let pane: AXUIElement
        private let pressedBack: [AXUIElement]

        enum Failure: Error { case noMixer, view(String) }

        static func show(runtime: AXLogicProElements.Runtime, timing: MixerPopupTiming) async -> Result<WholeMixer, Failure> {
            func read() -> (window: AXUIElement, pane: AXUIElement, mixer: AXUIElement, view: AXLogicProElements.MixerPresentationRead)? {
                guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                      let binding = try? AXLogicProElements.mixerPopulationAreaLookup(in: window, runtime: runtime).binding,
                      let pane = binding.owners.last,
                      let view = try? AXLogicProElements.mixerPresentationRead(binding: binding, runtime: runtime.ax, checking: {}) else { return nil }
                return (window, pane, binding.mixer, view)
            }
            guard let first = read() else { return .failure(.noMixer) }
            let ax = runtime.ax
            func button(_ role: String, _ label: AXLocalePolicy.LabelSet, in elements: [AXUIElement]) -> AXUIElement? {
                let found = elements.filter { AXHelpers.getRole($0, runtime: ax) == role
                    && AXHelpers.getDescription($0, runtime: ax).map { label.containsNormalized($0) } == true }
                return found.count == 1 ? found[0] : nil
            }
            var back: [AXUIElement] = []
            func undo() { for element in back.reversed() { _ = AXHelpers.performAction(element, kAXPressAction as String, runtime: ax) } }
            if first.view.presentation.mode != "all" {
                let views = ["single": AXLocalePolicy.mixerPresentationSingle, "tracks": AXLocalePolicy.mixerPresentationTracks]
                guard let mode = first.view.presentation.mode, let label = views[mode],
                      let old = button(kAXRadioButtonRole as String, label, in: first.view.elements),
                      let all = button(kAXRadioButtonRole as String, AXLocalePolicy.mixerPresentationAll, in: first.view.elements) else {
                    return .failure(.view("the Mixer's view buttons did not read"))
                }
                _ = AXHelpers.performAction(all, kAXPressAction as String, runtime: ax)
                back.append(old)
                guard await AccessibilityChannel.poll(timing.popup, every: timing.poll, { read()?.view.presentation.mode == "all" ? true : nil }) == true else {
                    undo(); return .failure(.view("the Mixer did not change to All view"))
                }
            }
            let filters: [(String, AXLocalePolicy.LabelSet)] = [
                ("audio", AXLocalePolicy.mixerTypeFilterAudio), ("instrument", AXLocalePolicy.mixerTypeFilterInstrument),
                ("aux", AXLocalePolicy.mixerTypeFilterAux), ("bus", AXLocalePolicy.mixerTypeFilterBus),
                ("input", AXLocalePolicy.mixerTypeFilterInput), ("output", AXLocalePolicy.mixerTypeFilterOutput),
                ("master_vca", AXLocalePolicy.mixerTypeFilterMasterVCA), ("midi", AXLocalePolicy.mixerTypeFilterMIDI),
            ]
            for (key, label) in filters {
                guard let now = read() else { undo(); return .failure(.noMixer) }
                guard case .some(.some(let on)) = now.view.presentation.typeFilters[key] else {
                    undo(); return .failure(.view("the Mixer's '\(key)' filter button did not read"))
                }
                if on { continue }
                guard let box = button(kAXCheckBoxRole as String, label, in: now.view.elements) else {
                    undo(); return .failure(.view("the Mixer's '\(key)' filter button did not read"))
                }
                _ = AXHelpers.performAction(box, kAXPressAction as String, runtime: ax)
                back.append(box)
                guard await AccessibilityChannel.poll(timing.popup, every: timing.poll, {
                    read()?.view.presentation.typeFilters[key] == .some(.some(true)) ? true : nil }) == true else {
                    undo(); return .failure(.view("the Mixer's '\(key)' filter did not turn on"))
                }
            }
            guard let now = back.isEmpty ? first : read() else { undo(); return .failure(.noMixer) }
            return .success(.init(window: now.window, mixer: now.mixer, pane: now.pane, pressedBack: back))
        }

        /// Puts the view and the filters back as they were.
        func restore(runtime: AXHelpers.Runtime) {
            for element in pressedBack.reversed() { _ = AXHelpers.performAction(element, kAXPressAction as String, runtime: runtime) }
        }

        /// Every strip, or nil when one child did not say what it is.
        func strips(runtime: AXHelpers.Runtime) -> [AXUIElement]? {
            guard let read = AXLogicProElements.stripEnumeration(in: mixer, runtime: runtime), read.unreadableChildren == 0 else { return nil }
            return read.strips
        }

        func routing(runtime: AXHelpers.Runtime) -> [AuxBus.Strip]? {
            strips(runtime: runtime)?.map { AccessibilityChannel.routing(of: $0, runtime: runtime) }
        }
    }

    static func routing(of strip: AXUIElement, runtime: AXHelpers.Runtime) -> AuxBus.Strip {
        let name = try? AXPluginInstanceIdentity.stripNameResult(strip, runtime: runtime).get()
        let sends = sendEvidence(of: strip, runtime: runtime)
        return AuxBus.Strip(name: name, input: AXLogicProElements.inputSlotReading(in: strip, runtime: runtime),
                            output: AXLogicProElements.outputSlotReading(in: strip, runtime: runtime),
                            sends: sends?.slots, knobs: sends?.clusters ?? [])
    }
}
