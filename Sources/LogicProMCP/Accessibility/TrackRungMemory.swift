import ApplicationServices
import Foundation

/// What this Logic process and this open document were observed to do with an actuation that
/// reports success and changes nothing.
///
/// Measured on Logic Pro 13.0 (7801): AXPress on the track-header Mute, Solo and Record Enable
/// checkboxes is acknowledged and never changes the value (60 of 60), and the track-header rail's
/// AXSelectedChildren setter is acknowledged and never moves the selection (6 of 6 in 6 s). On
/// Logic 12.3 the Solo press does flip. Which of these is true is a property of the running build,
/// so it is observed, not assumed: a rung is remembered as inert only after it was actuated, its
/// full poll window passed without the value or selection changing, and a later rung then produced
/// the change.
///
/// The memory holds for one scope, the Logic process id together with the open document. Any read
/// that names another scope drops everything first, so a relaunched Logic (new pid) or another
/// project starts from nothing and probes the rungs again. An unreadable scope is never a scope:
/// nothing is read from or written to the memory then.
///
/// Remembering a wrong answer costs time and never correctness. A skipped rung only removes an
/// actuation, and every outcome is still decided by the same read-back of the target.
final class TrackRungMemory: @unchecked Sendable {
    enum Rung: Hashable, Sendable {
        /// AXPress on a track-header checkbox, by button name ("Mute", "Solo", "Record").
        case press(String)
        /// The track-header rail's AXSelectedChildren write.
        case railSelectionWrite
    }

    struct Scope: Equatable, Sendable {
        let pid: pid_t
        let document: String
    }

    static let shared = TrackRungMemory()

    private let lock = NSLock()
    private var scope: Scope?
    private var inert: Set<Rung> = []

    // A remembered position orders challenges. It never substitutes for the live
    // singleton header and Mixer child at the decision boundary.
    struct Layout {
        let window: AXUIElement
        let mixer: AXUIElement
        let headers: [AXUIElement]
        let strips: [AXUIElement]
        let names: [String]
        let labels: [String]
        let all: Bool
        let filtered: Bool
        func matches(_ other: Layout) -> Bool {
            CFEqual(window, other.window) && CFEqual(mixer, other.mixer)
                && all == other.all && filtered == other.filtered
                && names == other.names && labels == other.labels
                && headers.elementsEqual(other.headers, by: { CFEqual($0, $1) })
                && strips.elementsEqual(other.strips, by: { CFEqual($0, $1) })
        }
    }
    private var layout: Layout?
    private var positions: [Int: Int] = [:]

    func hasStripHint(for row: Int) -> Bool { lock.withLock { positions[row] != nil } }

    @discardableResult
    func strip(for row: Int, in current: Scope, layout next: Layout, observed: Int? = nil) -> Int? {
        lock.withLock {
            adopt(current)
            if layout?.matches(next) != true {
                layout = next
                positions.removeAll()
            }
            if let observed {
                positions = positions.filter { $0.value != observed }
                positions[row] = observed
            }
            return positions[row]
        }
    }

    init() {}

    /// Whether `rung` was observed inert in exactly this scope.
    func isInert(_ rung: Rung, in current: Scope?) -> Bool {
        guard let current else { return false }
        return lock.withLock {
            adopt(current)
            return inert.contains(rung)
        }
    }

    func recordInert(_ rung: Rung, in current: Scope?) {
        guard let current else { return }
        lock.withLock {
            adopt(current)
            inert.insert(rung)
        }
    }

    /// Drop one rung, because it was seen to work or because the rung that was meant to replace
    /// it did not deliver.
    func forget(_ rung: Rung) {
        lock.withLock { _ = inert.remove(rung) }
    }

    private func adopt(_ current: Scope) {
        if scope != current {
            scope = current
            inert.removeAll()
            layout = nil
            positions.removeAll()
        }
    }
}

extension AXLogicProElements {
    /// The Logic process and the document of its main window, or nil when either does not read.
    static func trackRungScope(runtime: Runtime) -> TrackRungMemory.Scope? {
        guard let pid = runtime.logicProPID(),
              let window = mainWindow(runtime: runtime),
              case .success(.some(let document)) = projectPickerDocumentRead(window, runtime: runtime),
              !document.isEmpty else { return nil }
        return TrackRungMemory.Scope(pid: pid, document: document)
    }
}
