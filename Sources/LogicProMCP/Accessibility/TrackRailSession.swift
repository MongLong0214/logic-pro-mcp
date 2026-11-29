import ApplicationServices
import Foundation

/// The track-header rail found by the first read of a region, held for that region only, for reads
/// that prepare a decision.
///
/// Locating the rail walks Logic's window tree and costs about 80 ms on Logic 13. Inside a region
/// the first walk's result is held and each later lookup proves it is still a track-header rail of
/// the same window and document before using it; anything that cannot be proven walks again:
///
/// - the main window is still the window the rail was found in (same element), and still shows the
///   same document, read as a non-empty string;
/// - the rail still has the role discovery looks for (a group) and is still attached under that
///   window (its parent chain reaches it); and
/// - the rail still passes the predicate that found it (layout-item children, one of them selected,
///   or the Track Headers description).
///
/// The proof is that the element is still a track-header rail of the current window and document,
/// not that discovery would pick it first among several: a new `Track Headers` list in the same
/// window is not detected by it. So a region never contains a read that can decide: the gate in
/// front of a key, the poll that settles a selection, the custody read in front of a write and the
/// verification all run under `TrackRailSession.fresh`, or outside any region, and walk. Only a
/// rail found by the group predicate, the shape Logic 12 and 13 expose, is held. Nothing is kept
/// after the region returns.
final class TrackRailSession: @unchecked Sendable {
    @TaskLocal static var current: TrackRailSession?

    private struct Held {
        let window: AXUIElement
        let group: AXUIElement
        let document: String
    }

    private let lock = NSLock()
    private var held: Held?

    /// Bound on the parent chain that ties the rail to its window.
    static let maximumAncestorDepth = 24

    /// Run `operation` with a fresh session for its lifetime.
    static func scoped<T>(_ operation: () throws -> T) rethrows -> T {
        try $current.withValue(TrackRailSession(), operation: operation)
    }

    static func scoped<T>(_ operation: () async throws -> T) async rethrows -> T {
        try await $current.withValue(TrackRailSession(), operation: operation)
    }

    func hold(window: AXUIElement, group: AXUIElement, runtime: AXLogicProElements.Runtime) {
        guard case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(
            window, runtime: runtime), !document.isEmpty else {
            lock.withLock { held = nil }
            return
        }
        lock.withLock { held = Held(window: window, group: group, document: document) }
    }

    /// Run `operation` with no session: every rail lookup inside it walks for the rail.
    static func fresh<T>(_ operation: () throws -> T) rethrows -> T {
        try $current.withValue(nil, operation: operation)
    }

    /// The held rail when every condition above is read to hold now, else nil (and the hold is
    /// dropped).
    func provenRail(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let current = lock.withLock({ held }) else { return nil }
        guard let window = AXLogicProElements.mainWindow(runtime: runtime),
              CFEqual(window, current.window),
              case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(
                window, runtime: runtime),
              document == current.document,
              AXHelpers.getRole(current.group, runtime: runtime.ax) == (kAXGroupRole as String),
              Self.isAttached(current.group, under: window, runtime: runtime),
              AXLogicProElements.isTrackHeadersGroup(current.group, runtime: runtime.ax) else {
            lock.withLock { held = nil }
            return nil
        }
        return current.group
    }

    static func isAttached(_ element: AXUIElement, under window: AXUIElement,
                           runtime: AXLogicProElements.Runtime) -> Bool {
        !CFEqual(element, window) && AXLogicProElements.isElement(
            element, within: window, runtime: runtime, maximumDepth: maximumAncestorDepth)
    }
}
