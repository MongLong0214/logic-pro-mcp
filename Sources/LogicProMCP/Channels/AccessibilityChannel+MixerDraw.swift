@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// Where the Mixer stood (its first strip) before strips were drawn, and where it stands now.
    struct MixerDraw: Equatable, Sendable {
        let before: [Double]
        let after: [Double]
        let restored: Bool

        var fields: [String: Any] {
            var fields: [String: Any] = ["mixer_scroll_restored": restored]
            if !restored {
                fields["mixer_origin_before"] = before
                fields["mixer_origin_after"] = after
            }
            return fields
        }
    }

    /// Logic 13 names a strip's inserts when it first draws the strip and keeps the names after it
    /// has left the view again; until then an occupied insert reads "audio plug-in" (#862, measured
    /// with 27 tracks). AXScrollToVisible answers 0 and scrolls nothing, so visit both ends of the
    /// Mixer by its own View > Scroll To, ending on the side it stood on. A strip in neither view
    /// stays unread. Nil when nothing was scrolled. `permitted(true)` is asked for the way back.
    static func drawMixerStrips(_ mixer: AXUIElement, unread: () -> Bool,
                                permitted: (_ homeward: Bool) async -> Bool,
                                runtime: AXHelpers.Runtime, timing: MixerPopupTiming = .live) async -> MixerDraw? {
        func frames() -> [CGRect]? {
            guard let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime)?.strips,
                  !strips.isEmpty else { return nil }
            let found = strips.compactMap { AXLogicProElements.elementFrame($0, runtime: runtime) }
            return found.count == strips.count ? found : nil
        }
        func item(_ label: AXLocalePolicy.LabelSet, in menu: AXUIElement) -> AXUIElement? {
            guard case .success(let children) = AXHelpers.childrenResult(menu, runtime: runtime) else { return nil }
            let found = children.filter {
                AXHelpers.getRole($0, runtime: runtime) == kAXMenuItemRole as String
                    && AXHelpers.getTitle($0, runtime: runtime).map { label.matches($0, mode: .exact) } == true
            }
            return found.count == 1 ? found[0] : nil
        }
        guard unread(), let before = frames(), let view = AXLogicProElements.elementFrame(mixer, runtime: runtime),
              before.contains(where: { $0.minX < view.minX || $0.maxX > view.maxX }),
              let pane: AXUIElement = AXHelpers.getAttribute(mixer, kAXParentAttribute as String, runtime: runtime)
        else { return nil }

        var moved = false
        func scroll(to label: AXLocalePolicy.LabelSet, homeward: Bool) async {
            guard await permitted(homeward),
                  let button = mixerMenuButton(AXLocalePolicy.viewMenuBar, in: pane, runtime: runtime),
                  AXHelpers.getAttribute(button.button, kAXEnabledAttribute as String, runtime: runtime) as Bool? == true,
                  let menu = await MixerPopup.open(button.button, in: button.hosts, timing: timing, runtime: runtime)
            else { return }
            // `permitted` asks Logic by Apple event, which it does not answer while a menu is open.
            guard let entry = item(AXLocalePolicy.mixerScrollToMenuItem, in: menu.menu),
                  case .success(let submenus) = AXHelpers.childrenResult(entry, runtime: runtime),
                  submenus.count == 1, let leaf = item(label, in: submenus[0]),
                  AXHelpers.getAttribute(leaf, kAXEnabledAttribute as String, runtime: runtime) as Bool? == true,
                  menu.isOpen(runtime: runtime) else {
                _ = await menu.close(timing: timing, runtime: runtime)
                return
            }
            moved = true
            _ = AXHelpers.performAction(leaf, kAXPressAction as String, runtime: runtime)
            _ = await menu.close(chosen: true, timing: timing, runtime: runtime)
        }

        let ends = [AXLocalePolicy.mixerScrollToOutputsMenuItem, AXLocalePolicy.mixerTypeFilterAudio]
        let stops = before[0].minX < view.minX ? Array(ends.reversed()) : ends
        await scroll(to: stops[0], homeward: false)
        guard moved else { return nil }
        // The names came with the scroll. The bound only covers a strip neither end shows.
        _ = await poll(1, every: timing.poll) { () -> Bool? in unread() ? nil : true }
        await scroll(to: stops[1], homeward: true)
        let restored = await poll(1, every: timing.poll) { () -> Bool? in frames() == before ? true : nil } == true
        func origin(_ frame: CGRect?) -> [Double] { frame.map { [Double($0.minX), Double($0.minY)] } ?? [] }
        return MixerDraw(before: origin(before[0]), after: origin(restored ? before[0] : frames()?.first), restored: restored)
    }
}
