@preconcurrency import ApplicationServices
import Foundation

/// #1606: the track-header walk (about 667 AX nodes, about 44 ms on an 8-track project) was most
/// of a header fader write. The rail found by the last full walk is reused only when this call
/// sees the same window, the same rail rows (CFEqual, same order) and the same header names.
/// Any difference, or any unreadable witness, falls back to the full walk.
final class AXTrackHeaderRailCache: @unchecked Sendable {
    enum Outcome: String, Sendable {
        case hit
        case noEntry = "no_entry"
        case windowChanged = "window_changed"
        case rowsChanged = "rows_changed"
        case namesChanged = "names_changed"
        case picker
    }

    private struct Entry {
        let window: AXUIElement
        let rail: AXUIElement
        let rows: [AXUIElement]
        let names: [String]
    }

    static let shared = AXTrackHeaderRailCache()

    private let lock = NSLock()
    private var entry: Entry?
    private(set) var lastOutcome: Outcome?

    func reset() {
        lock.lock(); defer { lock.unlock() }
        entry = nil
        lastOutcome = nil
    }

    /// Header rows of `window`, from the cached rail when every witness still matches.
    func headers(in window: AXUIElement, runtime: AXLogicProElements.Runtime) -> AXLogicProElements.TrackHeaderRead {
        lock.lock(); defer { lock.unlock() }
        let outcome = validate(window: window, runtime: runtime)
        lastOutcome = outcome
        if outcome == .hit, let entry { return .read(entry.rows) }
        entry = nil
        let walk = AXLogicProElements.allTrackHeadersReadWithRail(in: window, runtime: runtime)
        if case .read(let rows) = walk.read, !rows.isEmpty, let rail = walk.rail,
           let names = Self.names(of: rows, runtime: runtime.ax) {
            entry = Entry(window: window, rail: rail, rows: rows, names: names)
        }
        return walk.read
    }

    private func validate(window: AXUIElement, runtime: AXLogicProElements.Runtime) -> Outcome {
        guard let entry else { return .noEntry }
        guard CFEqual(entry.window, window) else { return .windowChanged }
        // The full walk refuses a project picker (or an unreadable window document); so does a hit.
        guard !AXLogicProElements.projectPickerPreventsTrackRead(window, runtime: runtime) else { return .picker }
        guard case .read(let rows) = AXLogicProElements.enumerateTrackHeaderRows(in: entry.rail, runtime: runtime.ax),
              rows.count == entry.rows.count,
              zip(rows, entry.rows).allSatisfy({ CFEqual($0, $1) }) else { return .rowsChanged }
        guard Self.names(of: rows, runtime: runtime.ax) == entry.names else { return .namesChanged }
        return .hit
    }

    /// The name each header shows: the description of its first text field. nil when any is unreadable.
    private static func names(of rows: [AXUIElement], runtime: AXHelpers.Runtime) -> [String]? {
        var names: [String] = []
        for row in rows {
            guard case .success(let children) = AXHelpers.childrenResult(row, runtime: runtime),
                  let field = children.first(where: { AXHelpers.getRole($0, runtime: runtime) == kAXTextFieldRole as String }),
                  case .success(.some(let name)) = AXHelpers.getAttributeResult(
                    field, kAXDescriptionAttribute as String, runtime: runtime) as Result<String?, AXHelpers.AXStatusError>
            else { return nil }
            names.append(name)
        }
        return names
    }
}
