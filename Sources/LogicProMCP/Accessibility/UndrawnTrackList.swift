import ApplicationServices
import Foundation
import os

/// The track list while the Mixer leaves no room for it (#2075).
///
/// Logic gives the lower pane the height it had last. When the Mixer takes all of it, the scroll area of the track
/// headers has the height 0 and no parent names it among its children any more: no search through the window finds the
/// list. The element itself lives on and follows the project, a new track appears in it (LB-259, 13.0.1, 2027-01-01).
/// So the list that was found last is kept, and read again where a caller permits it.
///
/// Only reading and the selection through the Mixer may permit it. The headers' frames lie behind the Mixer: a click at
/// their place would hit a strip.
enum UndrawnTrackList {
    @TaskLocal static var isPermitted = false

    struct Held: @unchecked Sendable {
        let window, rail: AXUIElement
    }

    /// Task-local so that tests that run at the same time keep their lists apart.
    @TaskLocal static var held = OSAllocatedUnfairLock<Held?>(initialState: nil)

    static func remember(_ rail: AXUIElement, in window: AXUIElement) {
        let found = Held(window: window, rail: rail)
        held.withLock { $0 = found }
    }

    /// The kept list of this window, when it still is one and each step to the window that is not named has no room.
    static func recall(in window: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
        guard isPermitted, let known = held.withLock({ $0 }), CFEqual(known.window, window),
              AXHelpers.getRole(known.rail, runtime: runtime) == kAXGroupRole as String,
              AXLogicProElements.isTrackHeadersGroup(known.rail, runtime: runtime) else { return nil }
        var child = known.rail, undrawn = false
        for _ in 0..<TrackRailSession.maximumAncestorDepth {
            guard !AXHelpers.walkStopped,
                  let parent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute, runtime: runtime),
                  case .success(let children) = AXHelpers.childrenResult(parent, runtime: runtime) else { return nil }
            if !children.contains(where: { CFEqual($0, child) }) {
                guard let size = AXHelpers.getSize(child, runtime: runtime), size.height == 0 else { return nil }
                undrawn = true
            }
            if CFEqual(parent, window) { return undrawn ? known.rail : nil }
            child = parent
        }
        return nil
    }

    static let hint = "Logic shows no track list in its window while the Mixer is open. Usually the Mixer is so high that no room "
        + "is left for the tracks: drag its upper edge down, or hide it (X), and try again."

    /// Whether `hint` is the likely reason for a missing list.
    ///
    /// Only for the wording of an answer, so it must not read Help: that can move the focus, and it ends an inspection
    /// while a strip has the focus.
    static func isHiddenByMixer(in window: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        let outer = AXHelpers.HelpReadGuard.current
        let noHelp = AXHelpers.HelpReadGuard(allowHelpReads: false, stop: { outer?.stopped == true })
        return AXHelpers.HelpReadGuard.$current.withValue(noHelp) {
            if case .found = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime) { return true }
            return false
        }
    }
}
