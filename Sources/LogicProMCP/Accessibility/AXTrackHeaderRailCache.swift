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
        let names: [NameWitness]
    }

    /// The child handles only prove membership and order. A write always locates
    /// its control again on the current header.
    private struct NameWitness {
        let children: [AXUIElement]
        let fieldIndex: Int
        let name: String
        let rowDescription: String?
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
        guard !AXHelpers.walkStopped else { return .unreadable }
        let runtime = runtime.stopping(when: { AXHelpers.walkStopped })
        let outcome = validate(window: window, runtime: runtime)
        guard !AXHelpers.walkStopped else { return .unreadable }
        lastOutcome = outcome
        if outcome == .hit, let entry { return .read(entry.rows) }
        entry = nil
        let walk = AXLogicProElements.allTrackHeadersReadWithRail(in: window, runtime: runtime)
        if case .read(let rows) = walk.read, !rows.isEmpty, let rail = walk.rail,
           let names = Self.names(of: rows, runtime: runtime.ax), !AXHelpers.walkStopped {
            entry = Entry(window: window, rail: rail, rows: rows, names: names)
        }
        return AXHelpers.walkStopped ? .unreadable : walk.read
    }

    private func validate(window: AXUIElement, runtime: AXLogicProElements.Runtime) -> Outcome {
        guard let entry else { return .noEntry }
        guard CFEqual(entry.window, window) else { return .windowChanged }
        // The full walk refuses a project picker (or an unreadable window document); so does a hit.
        guard !AXLogicProElements.projectPickerPreventsTrackRead(window, runtime: runtime) else { return .picker }
        guard case .read(let rows) = AXLogicProElements.enumerateTrackHeaderRows(in: entry.rail, runtime: runtime.ax),
              rows.count == entry.rows.count,
              zip(rows, entry.rows).allSatisfy({ CFEqual($0, $1) }) else { return .rowsChanged }
        for (row, witness) in zip(rows, entry.names) {
            guard Self.matches(row, witness, runtime: runtime.ax) else { return .namesChanged }
        }
        return .hit
    }

    private static func nameField(in children: [AXUIElement], runtime: AXHelpers.Runtime) -> Int? {
        var field: Int?
        for (index, child) in children.enumerated() {
            guard let role = AXHelpers.getRole(child, runtime: runtime), !role.isEmpty else { return nil }
            if role == kAXTextFieldRole as String {
                guard field == nil else { return nil }
                field = index
            }
        }
        return field
    }

    private static func names(of rows: [AXUIElement], runtime: AXHelpers.Runtime) -> [NameWitness]? {
        var names: [NameWitness] = []
        for row in rows {
            guard case .success(let children) = AXHelpers.childrenResult(row, runtime: runtime),
                  let index = nameField(in: children, runtime: runtime),
                  case .success(.some(let name)) = AXHelpers.getAttributeResult(
                    children[index], kAXDescriptionAttribute as String, runtime: runtime) as Result<String?, AXHelpers.AXStatusError>,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            let description = AXHelpers.getDescription(row, runtime: runtime)
            names.append(NameWitness(children: children, fieldIndex: index, name: name,
                rowDescription: description?.range(of: name, options: .literal) == nil ? nil : description))
        }
        return names
    }

    private static func matches(_ row: AXUIElement, _ witness: NameWitness, runtime: AXHelpers.Runtime) -> Bool {
        guard case .success(let children) = AXHelpers.childrenResult(row, runtime: runtime),
              children.count == witness.children.count,
              zip(children, witness.children).allSatisfy({ CFEqual($0, $1) }) else { return false }
        // When the row also echoed the name, require that entire description
        // unchanged. Otherwise rediscover the field from every child role.
        if let expected = witness.rowDescription {
            guard let live = AXHelpers.getDescription(row, runtime: runtime),
                  live.utf8.elementsEqual(expected.utf8) else { return false }
        } else if nameField(in: children, runtime: runtime) != witness.fieldIndex {
            return false
        }
        let field = AXHelpers.getNonHelpAttributes(
            children[witness.fieldIndex], [kAXRoleAttribute as String, kAXDescriptionAttribute as String],
            runtime: runtime)
        guard case .success(let role) = field[0], role as? String == kAXTextFieldRole as String,
              case .success(let value) = field[1], let name = value as? String else { return false }
        return name.utf8.elementsEqual(witness.name.utf8)
    }
}
