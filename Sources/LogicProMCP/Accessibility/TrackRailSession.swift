import ApplicationServices
import Foundation

/// A preparation scope may reuse a rail. A deciding read drops that shortcut.
/// Track controls additionally retain the discovery path for one command, including
/// across settlement polls. A changed path requires discovery again, even if a
/// detached AX element continues to report its old parent and selection.
final class TrackRailSession: @unchecked Sendable {
    @TaskLocal static var current: TrackRailSession?

    @TaskLocal static var command: TrackRailSession?
    @TaskLocal static var deciding = false
    enum Part { case rail, mixer, controlBar, mixerButton }

    private struct Path {
        let window: AXUIElement
        let document: String
        let element: AXUIElement
        let role: String
        let description: String?
        let identifier: String?
        let links: [(parent: AXUIElement, children: [AXUIElement])]
    }
    private var paths: [Part: Path] = [:]

    @discardableResult
    func remember(_ part: Part, _ element: AXUIElement, window: AXUIElement,
                  runtime: AXLogicProElements.Runtime) -> AXUIElement {
        let ax = runtime.ax
        guard case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              !document.isEmpty, let role = AXHelpers.getRole(element, runtime: ax) else { return element }
        var links: [(AXUIElement, [AXUIElement])] = []
        var child = element
        while !CFEqual(child, window) {
            guard links.count < Self.maximumAncestorDepth, !AXHelpers.walkStopped,
                  let parent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute as String, runtime: ax),
                  case .success(let children) = AXHelpers.childrenResult(parent, runtime: ax),
                  children.contains(where: { CFEqual(child, $0) }) else { return element }
            links.append((parent, children))
            child = parent
        }
        let path = Path(window: window, document: document, element: element, role: role,
                        description: AXHelpers.getDescription(element, runtime: ax),
                        identifier: AXHelpers.getIdentifier(element, runtime: ax), links: links)
        lock.withLock { paths[part] = path }
        return element
    }

    func resolve(_ part: Part, window: AXUIElement, runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let path = lock.withLock({ paths[part] }) else { return nil }
        var valid = false
        defer { if !valid { _ = lock.withLock { paths.removeValue(forKey: part) } } }
        let ax = runtime.ax
        guard !AXHelpers.walkStopped, CFEqual(window, path.window),
              case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              document.utf8.elementsEqual(path.document.utf8),
              AXHelpers.getRole(path.element, runtime: ax) == path.role,
              AXHelpers.getDescription(path.element, runtime: ax) == path.description,
              AXHelpers.getIdentifier(path.element, runtime: ax) == path.identifier else { return nil }
        // Discovery excludes the Inspector by the combined metadata of each
        // ancestor. Help remains subject to the same editing guard as discovery.
        func eligible(_ element: AXUIElement) -> Bool {
            guard part == .mixer else { return true }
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
        guard eligible(path.element) else { return nil }
        var child = path.element
        for link in path.links {
            guard !AXHelpers.walkStopped,
                  let parent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute as String, runtime: ax),
                  CFEqual(parent, link.parent), eligible(parent), case .success(let children) = AXHelpers.childrenResult(parent, runtime: ax),
                  children.elementsEqual(link.children, by: { CFEqual($0, $1) }) else { return nil }
            child = parent
        }
        if part == .rail && path.role == kAXGroupRole as String,
           !AXLocalePolicy.trackHeadersDescription.containsNormalized(path.description),
           !AXLogicProElements.isTrackHeadersGroup(path.element, runtime: ax) { return nil }
        valid = true
        return path.element
    }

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

    /// A preferred list can appear under a sibling without changing our path.
    static func fresh<T>(_ operation: () throws -> T) rethrows -> T {
        try $deciding.withValue(true) { try $current.withValue(nil, operation: operation) }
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
