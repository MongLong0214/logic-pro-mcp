import ApplicationServices
import Foundation

/// The plug-in editor windows Logic opens while an OSC operation runs. Logic 13 opens the edited
/// insert's editor when the surface presses `/3/mInsertEdit/R/1` (LB-45); an operation closes
/// the ones that were not open when it started, so it leaves Logic's windows as it found them.
protocol OSCEditorWindowWatch: Sendable {
    /// How many editor windows are open now that were not at the start; nil: unreadable.
    func opened() async -> Int?
    /// Closes those windows through their close button's AXPress (no mouse, no focus) and
    /// reads back that each is gone.
    func closeOpened() async -> Bool
}

/// Editor windows by AX element identity: a window keeps its element while its title follows the
/// selected track, so a window open before the operation is never taken for a new one.
final class AXEditorWindowWatch: OSCEditorWindowWatch, @unchecked Sendable {
    private let before: [AXUIElement]
    private let runtime: AXLogicProElements.Runtime

    init?(runtime: AXLogicProElements.Runtime = .production) {
        guard case .success(let windows) = AXLogicProElements.pluginEditorWindows(runtime: runtime) else { return nil }
        before = windows
        self.runtime = runtime
    }

    private func new() -> [AXUIElement]? {
        guard case .success(let now) = AXLogicProElements.pluginEditorWindows(runtime: runtime) else { return nil }
        return now.filter { window in !before.contains { CFEqual($0, window) } }
    }

    func opened() async -> Int? { new()?.count }

    func closeOpened() async -> Bool {
        guard let windows = new() else { return false }
        for window in windows {
            guard let button: AXUIElement = AXHelpers.getAttribute(
                window, kAXCloseButtonAttribute as String, runtime: runtime.ax) else { return false }
            _ = AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax)
        }
        for _ in 0..<20 {
            if windows.allSatisfy({ AXLogicProElements.pluginEditorWindowIsOpen($0, runtime: runtime) == false }) {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }
}
