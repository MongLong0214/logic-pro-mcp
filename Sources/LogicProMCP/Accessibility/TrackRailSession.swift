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
/// after the region returns. An explicit selection command has a separate
/// scope below. Polls renew both directions of every owner link. Deciding
/// rail reads still rediscover the preferred list through fresh.
final class TrackRailSession: @unchecked Sendable {
    @TaskLocal static var current: TrackRailSession?

    private struct Held {
        let window: AXUIElement
        let group: AXUIElement
        let document: String
    }

    private let lock = NSLock()
    private var held: Held?
    // Keep owners across settlement polls, never child lists or selection bits.
    @TaskLocal static var selection: TrackRailSession?
    @TaskLocal static var rediscoveringSelection = false
    private var mixer: Held?
    private var selected: ControlSelection.Pairing?
    var pairing: ControlSelection.Pairing? {
        get { lock.withLock { selected } }
        set { lock.withLock { selected = newValue } }
    }

    func holdMixer(_ group: AXUIElement, window: AXUIElement, runtime: AXLogicProElements.Runtime) {
        guard case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              !document.isEmpty else { return }
        lock.withLock { mixer = Held(window: window, group: group, document: document) }
    }

    func provenMixer(in window: AXUIElement, runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let owner = lock.withLock({ mixer }) else { return nil }
        guard !AXHelpers.walkStopped, CFEqual(owner.window, window),
              case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              document.utf8.elementsEqual(owner.document.utf8),
              let role = AXHelpers.getRole(owner.group, runtime: runtime.ax),
              [kAXGroupRole as String, kAXLayoutAreaRole as String, kAXScrollAreaRole as String].contains(role),
              AXLogicProElements.isMixerNamedElement(owner.group, runtime: runtime.ax),
              linked(owner.group, to: window, runtime: runtime, checkingMixer: true) else {
            lock.withLock { mixer = nil }
            return nil
        }
        return owner.group
    }

    // A retired AX object may still name its parent. Check membership too.
    private func linked(_ group: AXUIElement, to window: AXUIElement, runtime: AXLogicProElements.Runtime, checkingMixer: Bool = false) -> Bool {
        let ax = runtime.ax
        // Discovery excludes the Inspector by the combined metadata of each
        // ancestor. Help remains subject to the same editing guard as discovery.
        func eligible(_ element: AXUIElement) -> Bool {
            guard checkingMixer else { return true }
            let fields = AXHelpers.getNonHelpAttributes(element,
                [kAXRoleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute] as [String], runtime: ax)
            guard case .success(let role as String) = fields[0], !AXHelpers.contentTableRoles.contains(role) else { return false }
            var words: [String] = []
            for field in fields.dropFirst() {
                switch field {
                case .success(let text as String): words.append(text)
                case .success(nil): continue
                case .failure(let error) where error.isDefinitiveAbsence: continue
                default: return false
                }
            }
            if let help = AXHelpers.getHelp(element, runtime: ax) { words.append(help) }
            return !AXLocalePolicy.mixerInspectorContext.containsAny(in: words.joined(separator: " ").lowercased())
        }
        guard eligible(group) else { return false }
        var child = group
        for _ in 0..<Self.maximumAncestorDepth {
            guard let parent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute, runtime: runtime.ax),
                  case .success(let children) = AXHelpers.childrenResult(parent, runtime: runtime.ax),
                  children.filter({ CFEqual($0, child) }).count == 1 else { return false }
            if CFEqual(parent, window) { return true }
            guard eligible(parent) else { return false }
            child = parent
        }
        return false
    }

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

    /// Deciding reads must discover a newly preferred rail even if the old group remains attached.
    static func fresh<T>(_ operation: () throws -> T) rethrows -> T {
        try $rediscoveringSelection.withValue(selection != nil || rediscoveringSelection) {
            try $current.withValue(nil) { try $selection.withValue(nil, operation: operation) }
        }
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
              (Self.selection === self ? linked(current.group, to: window, runtime: runtime)
                  : Self.isAttached(current.group, under: window, runtime: runtime)),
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
