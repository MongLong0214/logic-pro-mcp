import CoreGraphics
import Darwin
import Foundation

/// #942. Pure readers over the list `CGWindowListCopyWindowInfo` returns, so the post-leaf
/// settlement of `goto_position` can be decided from a measurement the parent took in-process.
///
/// Why the window server and not AX or AppleScript: an open Logic menu wedges AppleEvent dispatch
/// (-1712) and a modal dialog poisons every AX reading, so the two components that could be asked
/// "is a menu still up" are exactly the ones the leftover state disables. The window server is
/// neither, and `ProcessUtils.logicOwnsTheKeyboard` and `logicOwnedPopupMenuWindowCount` in
/// AccessibilityChannel+VerifiedPlugins already read it for the same reason.
///
/// Every function takes the raw list as an argument rather than calling CoreGraphics itself. That
/// is what lets each branch be driven from a fixture, and it is also what keeps the readings
/// consistent with each other: the caller reads the list once and puts every question to that one
/// array. A list that failed to come back never reaches these functions; the caller reports that
/// as unreadable, because a read that did not happen is not an empty screen.
enum LogicOnScreenWindows {
    struct Entry: Equatable, Sendable {
        let number: Int
        let layer: Int
        let bounds: CGRect?
        let name: String?
    }

    /// The layer the window server gives a popup menu. Read from CoreGraphics rather than spelled
    /// as 101 so a toolchain that moves it moves this with it.
    static var popupMenuLevel: Int { Int(CGWindowLevelForKey(.popUpMenuWindow)) }

    /// The rows Logic owns, with the keys the other readers need. A row without a window number
    /// or a layer is dropped: the window server documents both as keys every row carries, so a
    /// row missing one is malformed rather than a window in an unknown state, and the two readers
    /// this follows skip it as well.
    static func logicOwned(_ windows: [[String: Any]], logicPID: pid_t) -> [Entry] {
        windows.compactMap { window in
            guard let owner = ProcessUtils.pidValue(from: window[kCGWindowOwnerPID as String]), owner == logicPID,
                  let number = intValue(window[kCGWindowNumber as String]),
                  let layer = intValue(window[kCGWindowLayer as String]) else {
                return nil
            }
            return Entry(
                number: number,
                layer: layer,
                bounds: rect(window[kCGWindowBounds as String]),
                name: window[kCGWindowName as String] as? String
            )
        }
    }

    /// How many Logic-owned windows sit at exactly the popup-menu layer. Exactly, because a Logic
    /// window one level up is a different kind of surface and another process's popup is not
    /// Logic's menu; neither is something an Escape sent to Logic would close.
    static func popupMenuCount(_ windows: [[String: Any]], logicPID: pid_t) -> Int {
        let level = popupMenuLevel
        return logicOwned(windows, logicPID: logicPID).filter { $0.layer == level }.count
    }

    /// The most a pop-up menu's window may stand out from its AXMenu on one side, in points.
    ///
    /// macOS 26.3 draws the window at the menu's own frame: margin 0. macOS 27.3.1 draws it 75 pt larger on every
    /// side, a 467 x 350 pt window around a 317 x 200 pt menu (measured by an outside tester on Logic 13.0.1, #2048).
    /// 100 keeps that with a third to spare for another display scale. It is not a bound on the menu's size: a
    /// one-row menu gets the same 75 pt, so a limit relative to the menu would refuse exactly the small menus.
    static let menuWindowMarginLimit: CGFloat = 100

    /// Whether `window`, the frame of a window at the pop-up menu layer, is the window of the AXMenu at `origin` and
    /// `size`: it holds the menu with one and the same margin on all four sides, from 0 up to `menuWindowMarginLimit`.
    /// A window that is off-centre, smaller than the menu or farther out is another object. This is one witness
    /// among the others every caller still requires (one such window, Logic's process, the menu's own parents); it
    /// never places a click, which goes to the menu's elements.
    static func window(_ window: CGRect, holdsMenuAt origin: CGPoint?, size: CGSize?) -> Bool {
        guard let origin, let size, !window.isNull, !window.isInfinite,
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return false }
        let left = origin.x - window.minX, top = origin.y - window.minY
        let right = window.maxX - (origin.x + size.width), bottom = window.maxY - (origin.y + size.height)
        return left == top && left == right && left == bottom && left >= 0 && left <= menuWindowMarginLimit
    }

    /// The layer the window server gives a modal panel, read from CoreGraphics like the menu's.
    static var modalPanelLevel: Int { Int(CGWindowLevelForKey(.modalPanelWindow)) }

    /// The window whose owner keystrokes go to: the first one, front to back, at the normal level
    /// or at the modal-panel level. The modal-panel level is there because an alert another process
    /// raises sits at it in front of Logic and takes the keyboard. Measured 2026-10-02: two
    /// UserNotificationCenter permission prompts at layer 8 over a frontmost Logic, Logic's own Go
    /// To Position dialog demoted from 8 to 0 behind them, `lsappinfo front` naming
    /// UserNotificationCenter, and key 53 at the HID tap closing nothing of Logic's. The first
    /// normal-level window was Logic's, so a reader of layer 0 alone said Logic had the keyboard.
    /// A floating window (layer 3) is still passed over, as before: another app's floating panel
    /// in front of Logic does not take Logic's keyboard by being there.
    ///
    /// Driven the same day under one of those prompts: a server on the layer-0 rule answered
    /// `already_frontmost`; one on this rule found the keyboard elsewhere and activated Logic, and
    /// Logic's dialog came back to layer 8 in front of the prompt. Once that dialog closed, the
    /// prompt was again the first window at either level while `lsappinfo front` named Logic, so
    /// this reads the prompt's owner and the frontmost gate refuses until the prompt is answered:
    /// a refusal that may be needless, never a keystroke into the prompt.
    static func keyboardWindow(_ windows: [[String: Any]]) -> [String: Any]? {
        let modalPanel = modalPanelLevel
        return windows.first { window in
            let layer = intValue(window[kCGWindowLayer as String])
            return layer == 0 || layer == modalPanel
        }
    }

    /// Whether the process that owns the keyboard is Logic, read as `ProcessUtils.logicOwnsTheKeyboard`
    /// reads it. Two readings must agree: the owner of `keyboardWindow`, and, when the
    /// accessibility server answered, the application it names as focused
    /// (`ProcessUtils.focusedApplicationPID`). The second is there because an application with no
    /// window on screen holds the keyboard without appearing in the list. Measured 2026-10-02 in
    /// Korean: with Finder activated and no Finder window open, which is what a click on the
    /// desktop does, Logic's Go To Position dialog dropped from layer 8 to 0 and stayed the first
    /// window at either level, so the window rule alone said Logic, while `lsappinfo front` and
    /// the system-wide AXFocusedApplication both named Finder. With a Finder window open, that
    /// window came first and the window rule said Finder too.
    ///
    /// A focused application that was not read leaves the window reading to answer alone, which is
    /// what this answered before the second reading existed; it is never read as "not Logic".
    /// This one answers nil, rather than false, when there is no keyboard window or its owner
    /// cannot be read: an Escape must not be sent on the strength of a reading that was not taken.
    static func keyboardOwnerIsLogic(
        _ windows: [[String: Any]], logicPID: pid_t, focusedApplicationPID: pid_t?
    ) -> Bool? {
        guard let window = keyboardWindow(windows),
              let owner = ProcessUtils.pidValue(from: window[kCGWindowOwnerPID as String]) else { return nil }
        guard owner == logicPID else { return false }
        if let focusedApplicationPID, focusedApplicationPID != logicPID { return false }
        return true
    }

    /// Logic-owned windows that were not on screen in `baseline`, the menu layer excluded. The
    /// menu is counted by `popupMenuCount`; what this answers is whether the leaf click left a
    /// window behind, which is the Go To Position dialog if it is anything the parent opened.
    static func appearedSince(
        baseline: Set<Int>, in windows: [[String: Any]], logicPID: pid_t
    ) -> [Entry] {
        let level = popupMenuLevel
        return logicOwned(windows, logicPID: logicPID).filter {
            !baseline.contains($0.number) && $0.layer != level
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int {
            return int
        }
        if let number = value as? NSNumber {
            return number.intValue
        }
        return nil
    }

    private static func rect(_ value: Any?) -> CGRect? {
        guard let dictionary = value as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: dictionary as CFDictionary)
    }
}
