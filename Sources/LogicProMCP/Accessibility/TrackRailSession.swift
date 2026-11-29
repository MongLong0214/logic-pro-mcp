import ApplicationServices
import Foundation

/// The track-header rail one track operation found, held for the length of that operation only.
///
/// Locating the rail walks Logic's window tree and costs about 80 ms on Logic 13. A mute, solo,
/// arm or select call used to do it a dozen times, once per read of the headers. Inside a session
/// the first walk's result is held and each later lookup proves it is still the rail before it
/// is used. Anything that cannot be proven falls back to the same walk as before. What is proven:
///
/// - the main window is still the window the rail was found in (same element), and still shows the
///   same document, read as a non-empty string;
/// - the rail still has the role discovery looks for (a group) and is still attached under that
///   window (its parent chain reaches it); and
/// - the rail still passes the predicate that found it (layout-item children, one of them selected,
///   or the Track Headers description).
///
/// The proof is that this element is still a track-header rail of the current window and document,
/// not that the walk would pick it first among several: a rail that discovery would now prefer (a
/// new `Track Headers` list in the same window) is not detected by it. The reads that decide
/// something, the selection write, the gate in front of a key and the verification, therefore drop
/// the held rail first and read the one discovery finds. Only a rail found by the group predicate,
/// the shape Logic 12 and 13 expose, is held: that is the one predicate that can be re-run on the
/// element alone. A session is created by an operation and
/// dropped when it returns; nothing is kept between operations.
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

    /// Forget the held rail: the next lookup walks for it again and holds what discovery finds.
    func drop() { lock.withLock { held = nil } }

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
        var cursor = element
        for _ in 0..<maximumAncestorDepth {
            guard let parent: AXUIElement = AXHelpers.getAttribute(
                cursor, kAXParentAttribute, runtime: runtime.ax) else { return false }
            if CFEqual(parent, window) { return true }
            cursor = parent
        }
        return false
    }
}
