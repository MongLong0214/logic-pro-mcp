import ApplicationServices
import Foundation

/// Issuance-time, process-local custody. Never encoded or reconstructed from a name/index.
enum AXTrackBinding {
    /// Positive structural contradictions (a bound header observed as a stack
    /// header, or absent from its rail) seen during one operation. They are facts
    /// about the carrier at observation time, so a refusal must still retire the
    /// references they contradict; a later flat read cannot revive them.
    final class StructuralContradictions: @unchecked Sendable {
        private let lock = NSLock()
        private var carriers: [(window: AXUIElement, header: AXUIElement, document: String)] = []
        func record(window: AXUIElement, header: AXUIElement, document: String) {
            lock.withLock { carriers.append((window, header, document)) }
        }
        func contradicts(_ binding: Binding) -> Bool {
            lock.withLock {
                carriers.contains {
                    CFEqual($0.window, binding.window) && CFEqual($0.header, binding.header)
                        && $0.document.utf8.elementsEqual(binding.document.utf8)
                }
            }
        }
        var isEmpty: Bool { lock.withLock { carriers.isEmpty } }
    }
    @TaskLocal static var contradictions: StructuralContradictions?

    /// Only the owned temporary disclosure can create this non-Codable scope.
    /// Restoration or an observed loss ends it irreversibly, including recycled AX handles.
    final class Exposure: @unchecked Sendable {
        private let lock = NSLock()
        private var ended = false
        private var observedLoss = false
        let header: AXUIElement
        let disclosure: AXUIElement
        let runtime: AXLogicProElements.Runtime
        let originalHeaders: [AXUIElement]
        private let hiddenViewWindow: AXUIElement?
        private var controls: [(header: AXUIElement, disclosure: AXUIElement)]
        init(header: AXUIElement, disclosure: AXUIElement, runtime: AXLogicProElements.Runtime,
             originalHeaders: [AXUIElement] = [], hiddenViewWindow: AXUIElement? = nil) {
            self.header = header; self.disclosure = disclosure; self.runtime = runtime
            self.originalHeaders = originalHeaders
            self.hiddenViewWindow = hiddenViewWindow
            controls = [(header, disclosure)]
        }
        private func isHiddenControl(_ element: AXUIElement) -> Bool {
            hiddenViewWindow != nil && CFEqual(element, disclosure)
        }
        func observeHiddenView(control: AXUIElement?, shown: Bool?) {
            guard hiddenViewWindow != nil else { return }
            guard let control, CFEqual(control, disclosure), shown == true else { lose(); return }
        }
        func end() { lock.withLock { ended = true } }
        /// A sampled terminal fact, not a fresh AX ownership check.
        var hasEnded: Bool { lock.withLock { ended } }
        var hasObservedLoss: Bool { lock.withLock { observedLoss } }
        private func lose() { lock.withLock { ended = true; observedLoss = true } }

        /// Consume the actual collector's sampled facts; a later retry cannot
        /// erase a positively observed closed/missing acquired disclosure.
        func observeHeaders(_ headers: [AXUIElement]) {
            let held = lock.withLock { controls }
            if held.contains(where: { target in headers.filter { CFEqual($0, target.header) }.count != 1 }) { lose() }
        }
        func observeStackState(header: AXUIElement, isStackHeader: Bool?, collapsed: Bool?) {
            let owned = lock.withLock { controls.contains { CFEqual($0.header, header) && !isHiddenControl($0.disclosure) } }
            if owned, collapsed == true || isStackHeader == false { lose() }
        }
        func observeDisclosureChildren(header: AXUIElement, children: [AXUIElement], selected: AXUIElement?) {
            let held = lock.withLock { controls.first { CFEqual($0.header, header) && !isHiddenControl($0.disclosure) } }
            guard let held else { return }
            guard let selected, CFEqual(selected, held.disclosure),
                  children.filter({ CFEqual($0, held.disclosure) }).count == 1 else { lose(); return }
        }
        /// Forward ownership checks consume their actual samples, including
        /// discovery reads made before a later successful control reread.
        func observeRole(element: AXUIElement, role: String?) {
            let owned = lock.withLock { controls.contains { CFEqual($0.disclosure, element) } }
            if owned, role != (isHiddenControl(element) ? kAXCheckBoxRole as String : kAXDisclosureTriangleRole as String) { lose() }
        }
        func observeChildren(element: AXUIElement, children: [AXUIElement]) {
            let held = lock.withLock { controls.first { CFEqual($0.header, element) && !isHiddenControl($0.disclosure) } }
            if let held, children.filter({ CFEqual($0, held.disclosure) }).count != 1 { lose() }
        }
        func observeValue(header: AXUIElement, disclosure: AXUIElement, value: Int?) {
            let owned = lock.withLock { controls.contains {
                CFEqual($0.header, header) && CFEqual($0.disclosure, disclosure)
            } }
            if owned, value != 1 { lose() }
        }
        func retainAcquiredDisclosure(header: AXUIElement, disclosure: AXUIElement) -> Bool {
            lock.withLock {
                guard !ended, !controls.contains(where: {
                    (!isHiddenControl($0.disclosure) && CFEqual($0.header, header)) || CFEqual($0.disclosure, disclosure)
                }) else { return false }
                controls.append((header, disclosure))
                return true
            }
        }
        var isCurrent: Bool {
            let held = lock.withLock { ended ? [] : controls }
            guard !held.isEmpty else { return false }
            guard held.allSatisfy({
                if isHiddenControl($0.disclosure) {
                    guard let window = hiddenViewWindow,
                          case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime),
                          let reading = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime)
                    else { return false }
                    return CFEqual(reading.control, disclosure) && reading.shown
                }
                return AXLogicProElements.heldTrackDisclosureValue(header: $0.header, disclosure: $0.disclosure, runtime: runtime) == 1
            })
            else { lose(); return false }
            return !lock.withLock { ended }
        }
    }

    struct Binding: @unchecked Sendable {
        /// Logic can recycle a child's header for a newly created Folder. CFEqual,
        /// ordinal and even an unchanged name therefore do not preserve its identity.
        /// Keep the observed ordinary/stack distinction; a sampled change is terminal.
        /// This corroborates custody, not a general logical-track identity provider.
        private final class ShapeContinuity: @unchecked Sendable {
            let stackHeader: Bool?
            private var population: [AXUIElement]?
            var headers: [AXUIElement]? { lock.withLock { population } }
            private var renewed: AXUIElement?
            func header(_ issued: AXUIElement) -> AXUIElement { lock.withLock { renewed ?? issued } }
            func replace(_ old: AXUIElement, with fresh: AXUIElement, issued: AXUIElement) {
                lock.withLock {
                    guard !retired, let index = population?.firstIndex(where: { CFEqual($0, old) }) else { return }
                    if CFEqual(renewed ?? issued, old) { renewed = fresh }
                    population?[index] = fresh
                }
            }
            private let lock = NSLock()
            private var retired = false
            init(_ stackHeader: Bool?, headers: [AXUIElement]?) {
                self.stackHeader = stackHeader; self.population = headers
            }
            var isCurrent: Bool { stackHeader != nil && headers?.isEmpty == false && !lock.withLock { retired } }
            func matchesPopulation(_ current: [AXUIElement]?) -> Bool {
                guard let headers, let current else { return false }
                return headers.count == current.count && headers.allSatisfy { expected in
                    headers.filter({ CFEqual($0, expected) }).count == 1
                        && current.filter({ CFEqual($0, expected) }).count == 1
                }
            }
            func observePopulation(_ current: [AXUIElement]) -> Bool {
                let matches = matchesPopulation(current)
                return lock.withLock {
                    if !matches { retired = true }
                    return !retired
                }
            }
            func observe(_ current: Bool?) -> Bool {
                guard let current, let stackHeader else { return false }
                return lock.withLock {
                    if current != stackHeader { retired = true }
                    return !retired
                }
            }
        }

        let window: AXUIElement
        private let issuedHeader: AXUIElement
        var header: AXUIElement { shape.header(issuedHeader) }
        func renewOrderedEditorRow(_ old: AXUIElement, with fresh: AXUIElement) {
            shape.replace(old, with: fresh, issued: issuedHeader)
        }
        let document: String
        let runtime: AXLogicProElements.Runtime
        let exposure: Exposure?
        private let shape: ShapeContinuity

        init(window: AXUIElement, header: AXUIElement, document: String, runtime: AXLogicProElements.Runtime,
             exposure: Exposure? = nil, observedStackHeader: Bool? = nil,
             observedHeaders: [AXUIElement]? = nil) {
            self.window = window; self.issuedHeader = header; self.document = document
            self.runtime = runtime; self.exposure = exposure
            // The ordinary population reader already sampled this without Help.
            // Other internal constructors take their own read-only baseline.
            let observed = observedStackHeader ?? (ExactTrackNameAdapter.operationPermitted()
                ? AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax).isStackHeader : nil)
            let population: [AXUIElement]?
            if let observedHeaders { population = observedHeaders }
            else if ExactTrackNameAdapter.operationPermitted(),
                    case .read(let current) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime) {
                population = current
            } else { population = nil }
            // An ordinary header can also be recycled for an ordinary track.
            // A changed population ends old custody; names and ordinals cannot
            // prove which logical track survived that structural edit.
            shape = ShapeContinuity(observed, headers: population)
        }

        var projectPath: String? {
            AXMixerStripBinding.projectPath(ofDocument: document)
        }

        private func sharesCarrier(with other: Binding) -> Bool {
            CFEqual(window, other.window) && CFEqual(header, other.header)
                && document.utf8.elementsEqual(other.document.utf8)
                && exposure === other.exposure
        }

        /// The registry calls this only with a newer population observation,
        /// before de-duplication can return any existing alias. Matching itself
        /// remains symmetric and never retires the newer observation.
        func observeNewerBinding(_ newer: Binding) {
            guard sharesCarrier(with: newer), newer.shape.isCurrent else { return }
            _ = shape.observe(newer.shape.stackHeader)
            if let headers = newer.shape.headers { _ = shape.observePopulation(headers) }
        }

        func matches(_ other: Binding) -> Bool {
            sharesCarrier(with: other) && shape.isCurrent && other.shape.isCurrent
                && shape.stackHeader == other.shape.stackHeader
                && ((shape === other.shape && ExactTrackNameAdapter.orderedBatch != nil)
                    || shape.matchesPopulation(other.shape.headers))
        }

        func currentIndex(in observation: AccessibilityChannel.HeldSelectionAssociation,
                          requiringPassiveRead: Bool = false, ownedPopup: AXUIElement? = nil) -> Int? {
            guard !requiringPassiveRead || ownedPopup == nil,
                  observation.retainsOriginalHeaderCarrier(self) else { return nil }
            return currentIndex(using: observation, requiringPassiveRead: requiringPassiveRead, ownedPopup: ownedPopup)
        }

        func currentIndex() -> Int? {
            currentIndex(using: nil)
        }

        private func currentIndex(using observation: AccessibilityChannel.HeldSelectionAssociation?,
                                  requiringPassiveRead: Bool = false, ownedPopup: AXUIElement? = nil) -> Int? {
            guard let index = currentScopeIndex(using: observation, ownedPopup: ownedPopup), ExactTrackNameAdapter.operationPermitted(),
                  shape.observe(AXValueExtractors.extractTrackStackState(
                    from: header, runtime: runtime.ax).isStackHeader),
                  // The deciding child-role reads may outlive the first scope
                  // proof. Renew the same window/document/unique membership.
                  currentScopeIndex(using: observation, requiringPassiveRead: requiringPassiveRead, ownedPopup: ownedPopup) == index else { return nil }
            return index
        }

        private func currentScopeIndex(using observation: AccessibilityChannel.HeldSelectionAssociation?,
                                       requiringPassiveRead: Bool = false, ownedPopup: AXUIElement? = nil) -> Int? {
            let scopeClosesInsideObservation = observation != nil && requiringPassiveRead
            guard ExactTrackNameAdapter.operationPermitted(), shape.isCurrent, exposure?.isCurrent ?? true,
                  projectPath != nil, currentWindowAndDocumentMatch() else { exposure?.end(); return nil }
            let observed: [AXUIElement]?
            if let observation {
                observed = observation.readOriginalHeaderPopulation(for: self,
                    requiringPassiveRead: scopeClosesInsideObservation, ownedPopup: ownedPopup, observingPopulation: {
                    _ = shape.observePopulation($0)
                })
            } else if let batch = ExactTrackNameAdapter.orderedBatch {
                // The ordered batch owns the full census at its boundaries.
                // Each intervening read must still prove this row and its window.
                guard let index = batch.index(self), batch.railBelongs(to: self),
                      currentWindowAndDocumentMatch() else { return nil }
                return index
            } else if case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime) {
                observed = headers
            } else { observed = nil }
            guard let headers = observed, ExactTrackNameAdapter.operationPermitted(),
                  shape.observePopulation(headers),
                  exposure?.isCurrent ?? true,
                  // Passive custody must follow the closing native window read.
                  // The scoped sampler performs that read before its final
                  // ownership and passive-focus checks; other paths retain it here.
                  scopeClosesInsideObservation || currentWindowAndDocumentMatch(),
                  ExactTrackNameAdapter.operationPermitted() else { exposure?.end(); return nil }
            let matches = headers.indices.filter { CFEqual(headers[$0], header) }
            return matches.count == 1 ? matches[0] : nil
        }

        /// Current indexes for many bindings from one validated rail per
        /// window/document scope: one discovery opens it, each binding's own
        /// header shape and the shared population are checked against it, and a
        /// second discovery must return the same rail unchanged. Never one
        /// whole-window traversal per binding.
        static func currentIndices(of bindings: [Binding]) -> [Int?] {
            var result = [Int?](repeating: nil, count: bindings.count)
            var pending = Array(bindings.indices)
            while let lead = pending.first {
                let scope = bindings[lead]
                let group = pending.filter {
                    CFEqual(bindings[$0].window, scope.window)
                        && bindings[$0].document.utf8.elementsEqual(scope.document.utf8)
                }
                pending.removeAll { group.contains($0) }
                guard ExactTrackNameAdapter.operationPermitted(), scope.currentWindowAndDocumentMatch(),
                      case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(
                        in: scope.window, runtime: scope.runtime) else {
                    for index in group { bindings[index].exposure?.end() }
                    continue
                }
                var found: [(Int, Int)] = []
                for index in group {
                    if let current = bindings[index].index(inValidatedRail: headers) { found.append((index, current)) }
                }
                guard case .read(let closing) = AXLogicProElements.allTrackHeadersVerifiedRead(
                        in: scope.window, runtime: scope.runtime),
                      closing.count == headers.count, zip(closing, headers).allSatisfy({ CFEqual($0, $1) }),
                      scope.currentWindowAndDocumentMatch() else { continue }
                for (index, current) in found { result[index] = current }
            }
            return result
        }

        private func index(inValidatedRail headers: [AXUIElement]) -> Int? {
            guard ExactTrackNameAdapter.operationPermitted(), shape.isCurrent, exposure?.isCurrent ?? true,
                  projectPath != nil, shape.observePopulation(headers),
                  shape.observe(AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax).isStackHeader)
            else { exposure?.end(); return nil }
            let matches = headers.indices.filter { CFEqual(headers[$0], header) }
            return matches.count == 1 ? matches[0] : nil
        }

        func currentWindowAndDocumentMatch() -> Bool {
            guard ExactTrackNameAdapter.operationPermitted(),
                  case .found(let currentWindow) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                  CFEqual(window, currentWindow),
                  let app = AXLogicProElements.appRoot(runtime: runtime),
                  case .success(.elements(let windows)) = AXHelpers.getAXUIElementArrayRead(
                    app, kAXWindowsAttribute as String, runtime: runtime.ax),
                  windows.filter({ CFEqual($0, window) }).count == 1,
                  case .success(let currentDocument?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
                  document.utf8.elementsEqual(currentDocument.utf8),
                  ExactTrackNameAdapter.operationPermitted() else { return false }
            return true
        }
    }

    @TaskLocal static var current: Binding?
    @TaskLocal static var corroboratedIndex: Int?
    @TaskLocal static var ordinaryRenameAcquisition = false
}


extension AXLogicProElements {
    // MARK: - Tracks

    struct HiddenTrackViewRead {
        let control: AXUIElement
        let shown: Bool
    }

    /// The held rail and its sibling legend, not another window's Hide button.
    /// This same status-preserving locator serves observation and owned exposure.
    static func hiddenTrackViewRead(headers: [AXUIElement], in window: AXUIElement,
                                    runtime: Runtime, exposure: AXTrackBinding.Exposure? = nil) -> HiddenTrackViewRead? {
        guard case .button(let reading) = hiddenTrackVisibility(headers: headers, in: window, runtime: runtime,
                                                               exposure: exposure, requireLegend: false) else { return nil }
        return reading
    }

    enum HiddenTrackVisibility {
        case absent
        case button(HiddenTrackViewRead)
        case unknown
    }

    static func hiddenTrackVisibility(headers: [AXUIElement], in window: AXUIElement, runtime: Runtime,
                                      exposure: AXTrackBinding.Exposure? = nil,
                                      requireLegend: Bool = true) -> HiddenTrackVisibility {
        let ax = runtime.ax
        guard let first = headers.first,
              let rail: AXUIElement = AXHelpers.getAttribute(first, kAXParentAttribute as String, runtime: ax),
              AXHelpers.getRole(rail, runtime: ax) == kAXGroupRole as String,
              AXLocalePolicy.trackHeadersDescription.matches(AXHelpers.getDescription(rail, runtime: ax)),
              case .success(let rows) = AXHelpers.childrenResult(rail, runtime: ax) else { return .unknown }
        exposure?.observeHeaders(rows)
        guard rows.count == headers.count && zip(rows, headers).allSatisfy({ CFEqual($0, $1) }),
              let scroll: AXUIElement = AXHelpers.getAttribute(rail, kAXParentAttribute as String, runtime: ax),
              AXHelpers.getRole(scroll, runtime: ax) == kAXScrollAreaRole as String,
              case .success(let scrollChildren) = AXHelpers.childrenResult(scroll, runtime: ax),
              scrollChildren.filter({ CFEqual($0, rail) }).count == 1,
              let headerSplit: AXUIElement = AXHelpers.getAttribute(scroll, kAXParentAttribute as String, runtime: ax),
              AXHelpers.getRole(headerSplit, runtime: ax) == kAXSplitGroupRole as String,
              case .success(let headerChildren) = AXHelpers.childrenResult(headerSplit, runtime: ax),
              headerChildren.filter({ CFEqual($0, scroll) }).count == 1,
              let split: AXUIElement = AXHelpers.getAttribute(headerSplit, kAXParentAttribute as String, runtime: ax),
              AXHelpers.getRole(split, runtime: ax) == kAXSplitGroupRole as String,
              case .success(let siblings) = AXHelpers.childrenResult(split, runtime: ax),
              siblings.filter({ CFEqual($0, headerSplit) }).count == 1 else { return .unknown }
        var ancestor = split
        var visited = [split]
        for _ in 0..<32 {
            if CFEqual(ancestor, window) { break }
            guard let parent: AXUIElement = AXHelpers.getAttribute(ancestor, kAXParentAttribute as String, runtime: ax),
                  !visited.contains(where: { CFEqual($0, parent) }),
                  case .success(let children) = AXHelpers.childrenResult(parent, runtime: ax),
                  children.filter({ CFEqual($0, ancestor) }).count == 1 else { return .unknown }
            ancestor = parent; visited.append(parent)
        }
        guard CFEqual(ancestor, window) else { return .unknown }
        var matches: [AXUIElement] = []
        var globalGroups: [AXUIElement] = []
        var hiddenGroup: AXUIElement?
        var unknownGroups: [AXUIElement] = []
        for sibling in siblings {
            if CFEqual(sibling, headerSplit) { continue }
            guard let role = AXHelpers.getRole(sibling, runtime: ax) else { return .unknown }
            guard role == kAXSplitGroupRole as String else { continue }
            guard case .success(let groups) = AXHelpers.childrenResult(sibling, runtime: ax) else { return .unknown }
            for group in groups {
                guard let role = AXHelpers.getRole(group, runtime: ax) else { return .unknown }
                guard role == kAXGroupRole as String else { continue }
                guard case .success(let controls) = AXHelpers.childrenResult(group, runtime: ax) else { return .unknown }
                for control in controls {
                    guard let role = AXHelpers.getRole(control, runtime: ax) else { return .unknown }
                    guard role == kAXCheckBoxRole as String else { continue }
                    guard case .success(.some(let description)) = AXHelpers.getAttributeResult(
                        control, kAXDescriptionAttribute as String, runtime: ax) as Result<String?, AXHelpers.AXStatusError>
                    else { return .unknown }
                    let label = description.components(separatedBy: "   ").first ?? description
                    if AXLocalePolicy.trackHiddenViewControl.matches(label) {
                        matches.append(control)
                        hiddenGroup = group
                    } else if AXLocalePolicy.globalTrackSwitches.contains(label) {
                        globalGroups.append(group)
                    } else {
                        unknownGroups.append(group)
                    }
                }
            }
        }
        if requireLegend {
            guard globalGroups.count == 1, let legend = globalGroups.first,
                  !unknownGroups.contains(where: { CFEqual($0, legend) }) else { return .unknown }
            if matches.isEmpty { return .absent }
            guard let hiddenGroup, CFEqual(legend, hiddenGroup) else { return .unknown }
        }
        guard matches.count == 1, let control = matches.first,
              let owner: AXUIElement = AXHelpers.getAttribute(control, kAXWindowAttribute as String, runtime: ax),
              CFEqual(owner, window),
              case .success(.some(let value)) = AXHelpers.getAttributeResult(
                control, kAXValueAttribute as String, runtime: ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
              value == 0 || value == 1 else { return .unknown }
        return .button(.init(control: control, shown: value == 1))
    }

    /// A track-header enumeration whose unsuccessful traversal cannot be
    /// confused with an empty, successfully read rail. Mutation verification
    /// uses this instead of `allTrackHeaders().count`: zero is evidence only in
    /// `.read([])`, never in `.unavailable` or `.unreadable`.
    enum TrackHeaderRead {
        case read([AXUIElement])
        case unavailable
        case unreadable
    }

    /// Failure-carrying counterpart for a mutation verdict. It is additive so
    /// callers of `TrackHeaderRead` retain their existing enum contract.
    enum VerifiedTrackHeaderRead {
        case read([AXUIElement])
        case unavailable
        case unreadable(stage: String, status: String)
    }

    /// Returns true when Logic's main window is the Choose Project picker
    /// (shown when no project is open). Any AXOutline/AXTable inside the picker
    /// describes template choices, NOT tracks — misidentifying them yields
    /// bogus resource payloads and rename/mute ops that silently fail.
    static func isProjectPickerWindow(_ window: AXUIElement, runtime: Runtime) -> Bool {
        let title = (AXHelpers.getTitle(window, runtime: runtime.ax) ?? "").lowercased()
        return AXLocalePolicy.projectPickerWindow.containsAny(in: title)
    }

    /// Preserve the raw payload before typing it: a failed read or a present
    /// malformed value cannot establish that a chooser has no document.
    static func projectPickerDocumentRead(
        _ window: AXUIElement,
        runtime: Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        // Without the raw status seam, nil is a best-effort answer that also
        // hides failures. It cannot establish the fact required by this read.
        guard case .some = runtime.ax.attributeValueResult else {
            return .failure(.malformedAttribute)
        }
        let raw: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            window, kAXDocumentAttribute as String, runtime: runtime.ax
        )
        switch raw {
        case .failure(let error) where error.isDefinitiveAbsence:
            return .success(nil)
        case .failure(let error):
            return .failure(error)
        case .success(nil):
            return .success(nil)
        case .success(let value?):
            guard CFGetTypeID(value) == CFStringGetTypeID(), let document = value as? String else {
                return .failure(.malformedAttribute)
            }
            return .success(document)
        }
    }

    /// A real document can have a chooser-shaped title. Only an observed
    /// document lets its rail through; absence or an unknown read retains the
    /// existing refusal instead of exposing a chooser's template rows.
    static func projectPickerPreventsTrackRead(_ window: AXUIElement, runtime: Runtime) -> Bool {
        guard isProjectPickerWindow(window, runtime: runtime) else { return false }
        if case .success(let document?) = projectPickerDocumentRead(window, runtime: runtime) {
            return document.isEmpty
        }
        return true
    }

    /// Find the track header area containing individual track rows.
    /// v3.1.8 (Issue #7) — outline/table fallback restricted to elements
    /// whose direct children contain `kAXLayoutItemRole`. The unconditional
    /// "first outline/table" fallback (pre-v3.1.8) silently matched the
    /// Inspector subtree when the Mixer panel was focused, causing
    /// `track.get_tracks` to surface Inspector field labels (`Mute:`,
    /// `Loop:`, ...) as track names — the v3.1.4 regression reported in #3.
    static func getTrackHeaders(runtime: Runtime = .production) -> AXUIElement? {
        // Inside one track operation the rail found by its first walk is reused while it is proven
        // to still be the rail of the same window and document (`TrackRailSession`).
        guard !AXHelpers.walkStopped else { return nil }
        let runtime = AXHelpers.searchEndsWithRequest ? runtime.stopping(when: { AXHelpers.walkStopped }) : runtime
        let session = TrackRailSession.command == nil ? TrackRailSession.current : nil
        if let rail = session?.provenRail(runtime: runtime) { return rail }
        guard let window = mainWindow(runtime: runtime) else { return nil }
        if projectPickerPreventsTrackRead(window, runtime: runtime) { return nil }
        let command = TrackRailSession.command
        if !TrackRailSession.deciding, let rail = command?.resolve(.rail, window: window, runtime: runtime) { return rail }
        if let command {
            // Resolve the same list / scroll / group priority in one batched
            // traversal, with the same respective depth limits as below.
            let candidates = trackHeaderCandidates(in: window, maxDepth: 10, runtime: runtime.ax, groupDepth: 8)
            if let rail = candidates.lists.first ?? candidates.scrollAreas.first ?? candidates.groups.first {
                return command.remember(.rail, rail, window: window, runtime: runtime)
            }
        }
        // Contracted / test-path lookups first.
        if let area = AXHelpers.findDescendant(
            of: window, role: kAXListRole, identifier: "Track Headers", outsideContentTables: true, runtime: runtime.ax
        ) {
            return command?.remember(.rail, area, window: window, runtime: runtime) ?? area
        }
        if let area = AXHelpers.findDescendant(
            of: window, role: kAXScrollAreaRole, identifier: AXLocalePolicy.mixerPresentationTracks.canonical, outsideContentTables: true, runtime: runtime.ax
        ) {
            return command?.remember(.rail, area, window: window, runtime: runtime) ?? area
        }

        // Live Logic 12 commonly exposes the track header rail as an AXGroup
        // inside the left scroll area rather than as an AXList/AXOutline.
        // Prefer the language-neutral selected-children structure, with
        // known ko/en descriptions retained as an explicit compatibility path.
        let groups = AXHelpers.findAllDescendants(of: window, role: kAXGroupRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax)
        if let headerGroup = groups.first(where: {
            isTrackHeadersGroup($0, runtime: runtime.ax)
        }) {
            session?.hold(window: window, group: headerGroup, runtime: runtime)
            return command?.remember(.rail, headerGroup, window: window, runtime: runtime) ?? headerGroup
        }

        // Hardened fallback: only accept outline / table whose direct
        // children contain at least one `AXLayoutItem` (the role Logic Pro
        // 12 uses for track header rows). This prevents the Inspector outline
        // — which contains AXGroup field rows, not AXLayoutItem — from being
        // returned as a "track headers" candidate.
        let outlines = AXHelpers.findAllDescendants(
            of: window, role: kAXOutlineRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax
        )
        let tables = AXHelpers.findAllDescendants(
            of: window, role: kAXTableRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax
        )
        for candidate in outlines + tables {
            guard !AXHelpers.walkStopped else { return nil }
            let children = AXHelpers.getChildren(candidate, runtime: runtime.ax)
            for child in children {
                guard !AXHelpers.walkStopped else { return nil }
                if AXHelpers.getRole(child, runtime: runtime.ax) == kAXLayoutItemRole as String {
                    return AXHelpers.walkStopped ? nil : candidate
                }
            }
        }
        return nil
    }

    /// Find a track header at a specific index (0-based).
    static func findTrackHeader(at index: Int, runtime: Runtime = .production) -> AXUIElement? {
        let rows = allTrackHeaders(runtime: runtime)
        guard index >= 0 && index < rows.count else { return nil }
        return rows[index]
    }

    /// Owned disclosure navigation reuses the shared status-preserving rail discovery,
    /// but cannot choose the first of competing named rails.
    static func uniqueTrackHeaderRail(in window: AXUIElement, runtime: Runtime,
                                      observingExposure: AXTrackBinding.Exposure? = nil,
                                      eventRows: EventListReadbackCollector.CensusRows? = nil, insideTables: Bool = false) -> AXUIElement? {
        guard case .complete(let candidates) = verifiedTrackHeaderCandidates(in: window, maxDepth: 32,
            runtime: runtime.ax, observingExposure: observingExposure, eventRows: eventRows, insideTables: insideTables) else { return nil }
        let rails = !candidates.lists.isEmpty ? candidates.lists
            : !candidates.scrollAreas.isEmpty ? candidates.scrollAreas : candidates.groups
        guard rails.count == 1,
              case .read(let rows) = enumerateTrackHeaderRows(in: rails[0], runtime: runtime.ax) else { return nil }
        observingExposure?.observeHeaders(rows)
        return rails[0]
    }

    static func heldTrackDisclosureValue(header: AXUIElement, disclosure: AXUIElement, runtime: Runtime) -> Int? {
        guard case .success(let children) = AXHelpers.childrenResult(header, runtime: runtime.ax) else { return nil }
        var triangles: [AXUIElement] = []
        for child in children {
            guard case .success(.some(let role)) = AXHelpers.getAttributeResult(
                child, kAXRoleAttribute as String, runtime: runtime.ax) as Result<String?, AXHelpers.AXStatusError> else { return nil }
            if role == kAXDisclosureTriangleRole as String { triangles.append(child) }
        }
        guard triangles.count == 1, CFEqual(triangles[0], disclosure),
              case .success(.some(let value)) = AXHelpers.getAttributeResult(
                disclosure, kAXValueAttribute as String, runtime: runtime.ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
              value == 0 || value == 1 else { return nil }
        return value.intValue
    }

    /// Select a track using Apple's standard AX API before falling back to
    /// synthesised mouse input. v3.0.9 breakthrough — Logic Pro 12 exposes the
    /// track-header rail as an `AXGroup` whose `AXSelectedChildren` attribute
    /// IS the project's authoritative track-selection input. This mirrors the
    /// AX pattern that already works for Library preset selection (v3.0.3):
    /// `SetAttr(parent, AXSelectedChildren, [targetChild])`.
    ///
    /// Prior versions (v3.0.3–v3.0.8) tried `AXPress` on the track header as
    /// step 1; `AXUIElementPerformAction` returned `.success` vacuously even
    /// though the header's only declared action is `AXShowMenu`, so the ladder
    /// exited early with a FALSE POSITIVE and selection never moved. That
    /// cascaded into `set_instrument` always loading onto whatever track was
    /// actually selected (usually index 0) regardless of the `index` param.
    ///
    /// The fix is a single AX write to the parent group. Fallbacks are kept
    /// for test doubles that expose the track-header structure without a
    /// writable `AXSelectedChildren` (and for extreme Logic build drift).
    ///
    /// Returns true unless `selectTrackOutcome` failed (`.failed` or `.mixerUnsettled`). A caller
    /// that acts on the selection, or answers for it, reads the outcome instead.
    static func selectTrackViaAX(
        at index: Int,
        runtime: Runtime = .production,
        heldHeader: AXUIElement? = nil,
        permittingWrite: (() -> Bool)? = nil,
        willWrite: (() -> Void)? = nil
    ) -> Bool {
        selectTrackOutcome(at: index, runtime: runtime, heldHeader: heldHeader,
                           permittingWrite: permittingWrite, willWrite: willWrite).permitsReadback
    }

    /// What one selection attempt did. A Mixer write that did not settle on the requested header
    /// is a failure here and at every caller: it is never read back by ordinal into a success.
    enum TrackSelectionOutcome: Equatable {
        /// The retained header settled as the only selected row.
        case selected
        /// A legacy rung's write was accepted with no settle proof; the caller's read-back decides.
        case acknowledged
        /// The Logic 13 Mixer route refused before writing: zero Mixer writes. The reason names why.
        case mixerRefused(String)
        /// A Mixer strip was written and the requested header did not settle as the only selected
        /// row. Whether a restore settled or not, this is a failure.
        case mixerUnsettled
        /// No header, custody lost, or every rung rejected.
        case failed

        /// False for a failure: the caller must not answer State A or act on the selection.
        var permitsReadback: Bool {
            switch self {
            case .selected, .acknowledged, .mixerRefused: return true
            case .mixerUnsettled, .failed: return false
            }
        }
    }

    /// A selection change must still be safe on the actual rail and header about to be written.
    typealias SelectionWriteGuard = (_ rail: AXUIElement, _ header: AXUIElement, _ verifiedOwner: Int?) -> Bool

    static func selectTrackOutcome(
        at index: Int,
        runtime: Runtime = .production,
        heldHeader: AXUIElement? = nil,
        permittingWrite: (() -> Bool)? = nil,
        willWrite notifyCaller: (() -> Void)? = nil,
        validateSelection: SelectionWriteGuard? = nil,
        requireMixer: Bool = false,
        associateAll: Bool = false,
        onRestore: ((String) -> Void)? = nil,
        onOtherOwner: ((Int) -> Void)? = nil,
        onFocusDetour: (() -> Void)? = nil
    ) -> TrackSelectionOutcome {
        guard let header = findTrackHeader(at: index, runtime: runtime),
              heldHeader.map({ CFEqual($0, header) }) ?? true else { return .failed }
        func permitted(on rail: AXUIElement? = nil, owner: Int? = nil) -> Bool {
            if let heldHeader {
                guard permittingWrite?() ?? true,
                      TrackRailSession.fresh({ findTrackHeader(at: index, runtime: runtime) })
                        .map({ CFEqual($0, heldHeader) }) ?? false else { return false }
            }
            guard permittingWrite?() ?? true else { return false }
            guard let validateSelection else { return true }
            guard let current = rail ?? TrackRailSession.fresh({ getTrackHeaders(runtime: runtime) })
            else { return false }
            return validateSelection(current, header, owner)
        }

        // The Mixer forbids AXHelp even inside willWrite. Region classification
        // needs AXHelp, so retain the baseline here and only mark actual writes
        // inside the guard. Never replace a prior surface or sweep baseline.
        let loan = ControlSelection.regions
        loan?.prepare(runtime)
        let willWrite: () -> Void = {
            loan?.capture(runtime)
            notifyCaller?()
        }

        // Logic 13.0 acknowledges rail writes without moving the selection. Older hosts
        // and hosts of unknown version retain the measured per-document rung order.
        if getTrackHeaders(runtime: runtime) != nil {
            // Where this process and document were already seen to acknowledge the rail write and
            // not move the selection (`TrackRungMemory`), the Mixer's setter goes first and the
            // rail write is the fallback. Only a visible singleton in both views
            // lets us omit the write. After it, the retained header proves selection.
            let rungScope = trackRungScope(runtime: runtime)
            let host = runtime.logicProPID().flatMap(runtime.observeHost)
            // Prefer the Mixer on newer releases, but only the measured host can
            // rule out a verified rail fallback when association refuses.
            let mixerOnly = requireMixer || (host?.logicVersion == "13.0" && host?.logicBuild == "7801")
            let railIsInert = mixerOnly || LogicProSupport.usesLogic13Behavior(host?.logicVersion)
                || runtime.rungMemory.isInert(.railSelectionWrite, in: rungScope)
            var mixerRefusal: String?
            var mixerUnchanged = false
            if railIsInert {
                if let row = exclusivelySelectedRow(runtime: runtime), row.index == index,
                   CFEqual(row.header, header), ControlSelection.mixerTargets(index, runtime: runtime, allowAbsent: !requireMixer) {
                    // No write is needed, but the caller's custody is asked as the write would
                    // have asked it: a caller that lost permission is never told `.selected`.
                    return permitted() ? .selected : .failed
                }
                switch selectViaMixerStrip(header: header, index: index, runtime: runtime, associateAll: associateAll,
                                           permitted: { permitted(owner: $0) }, willWrite: willWrite, onRestore: onRestore, onOtherOwner: onOtherOwner, onFocusDetour: onFocusDetour) {
                case .selected: return .selected
                case .custodyLost: return .failed
                case .unsettled:
                    // A strip was written and the selection moved somewhere else: terminal.
                    runtime.rungMemory.forget(.railSelectionWrite)
                    return .mixerUnsettled
                case .unsettledUnchanged:
                    if mixerOnly { return .mixerUnsettled }
                    // The Mixer write did nothing. What was remembered is an order, so the rail
                    // write is still tried below, as it would have been first.
                    runtime.rungMemory.forget(.railSelectionWrite)
                    mixerUnchanged = true
                // The Mixer route cannot be used for this layout: the rail write below is the
                // only rung left, as it was before anything was remembered.
                case .refused(let reason):
                    if mixerOnly { return .mixerRefused(reason) }
                    mixerRefusal = reason
                }
            }
            let arr = [header] as CFArray
            // The rail the write goes to is the one discovery finds now, and it holds the retained
            // header: a write to a rail that was retired in the meantime would land nowhere.
            guard let railNow = TrackRailSession.fresh({ getTrackHeaders(runtime: runtime) }),
                  isElement(header, within: railNow, runtime: runtime),
                  permitted(on: railNow) else { return .failed }
            willWrite()
            if AXHelpers.setAttribute(railNow, kAXSelectedChildrenAttribute, arr, runtime: runtime.ax) {
                // Measured on Logic 13.0 (7801): this setter returns success and the selection does
                // not move (the rail, the row's AXSelected and AXFocused, AXPress on the row or its
                // radio button all return 0 and change nothing). Only this same retained header,
                // settled as the only selected row, counts as done.
                // Undo can leave a group selected in the Mixer even when the
                // requested header was already the only selected Arrange row.
                if waitForExclusiveSelection(of: header, at: index, runtime: runtime),
                   ControlSelection.mixerTargets(index, runtime: runtime, allowAbsent: true) {
                    // The rail write did work here: it is not inert.
                    runtime.rungMemory.forget(.railSelectionWrite)
                    return .selected
                }
                // Already tried and refused above: the refusal stands.
                if let mixerRefusal { return .mixerRefused(mixerRefusal) }
                // Already written and ignored above: the rail write did not land either.
                if mixerUnchanged { return .mixerUnsettled }
                // The rail write was acknowledged without effect. The main Mixer's own
                // AXSelectedChildren is the one setter measured to move the selection.
                switch selectViaMixerStrip(header: header, index: index, runtime: runtime, associateAll: associateAll,
                                           permitted: { permitted(owner: $0) }, willWrite: willWrite, onRestore: onRestore, onOtherOwner: onOtherOwner, onFocusDetour: onFocusDetour) {
                case .selected:
                    // The rail write was acknowledged, the selection did not move through the
                    // whole poll, and the Mixer write then moved it.
                    runtime.rungMemory.recordInert(.railSelectionWrite, in: rungScope)
                    return .selected
                case .custodyLost: return .failed
                // Nothing was written to the Mixer: the caller's read-back reports the selection
                // the rail write left, which no write of ours moved to another header.
                case .refused(let reason): return .mixerRefused(reason)
                case .unsettled, .unsettledUnchanged: return .mixerUnsettled
                }
            }
        }

        // Step 2 — NSTableRow-style AXSelected=true (test-double path).
        if AXHelpers.isAttributeSettable(header, kAXSelectedAttribute, runtime: runtime.ax) == true {
            guard permitted() else { return .failed }
            willWrite()
            if AXHelpers.setAttribute(header, kAXSelectedAttribute, kCFBooleanTrue, runtime: runtime.ax) {
                return .acknowledged
            }
        }

        // Step 3 — AXPress on the header itself (test doubles that expose it).
        guard permitted() else { return .failed }
        willWrite()
        if AXHelpers.performAction(header, kAXPressAction, runtime: runtime.ax) {
            return .acknowledged
        }

        // Step 4 — child AXPress, but only on a child that could plausibly select the track.
        //
        // This used to press every child in order and stop at the first one that returned true.
        // Measured on Logic 12.3, a track header's children are, in order: "Has Focus" (radio),
        // "Individual Track Zoom" (splitter), a disclosure triangle, then Mute, Solo, Record Enable
        // and Input Monitoring (checkboxes), two sliders, and the name field. All of the pressable
        // ones accept AXPress, so if the first candidate declined, the ladder went on to press a
        // zoom splitter, a stack disclosure, and then Mute — toggling the user's mix while trying to
        // select a track, and reporting success because the press was accepted.
        //
        // Role alone separates them and needs no localized labels: a radio button and the name text
        // field are the only children that could carry selection; a checkbox, a splitter and a
        // disclosure triangle carry state that is not ours to change.
        let selectableRoles: Set<String> = [
            kAXRadioButtonRole as String,
            kAXTextFieldRole as String,
        ]
        for child in AXHelpers.getChildren(header, runtime: runtime.ax) {
            guard let role = AXHelpers.getRole(child, runtime: runtime.ax),
                  selectableRoles.contains(role) else { continue }
            guard permitted() else { return .failed }
            willWrite()
            if AXHelpers.performAction(child, kAXPressAction, runtime: runtime.ax) {
                return .acknowledged
            }
        }

        // ADR-001 coordinate ban: the former Step 5 (element-derived HID click on
        // the header's name area) is removed. Step 1 (AXSelectedChildren on the
        // parent group) is the live-verified primary that actually moves Logic's
        // selection (v3.0.9, 10/10 indices on a 10-track project), and
        // `track.select` also routes to the MCU channel — so failing closed here
        // preserves function without a coordinate fallback.
        return .failed
    }

    /// True when `element` is `container` or lies under it, by its parent chain (bounded). An
    /// element whose parent chain does not read is not within anything.
    static func isElement(_ element: AXUIElement, within container: AXUIElement, runtime: Runtime,
                          maximumDepth: Int = 24) -> Bool {
        var cursor = element
        for _ in 0..<maximumDepth {
            if CFEqual(cursor, container) { return true }
            guard let parent: AXUIElement = AXHelpers.getAttribute(
                cursor, kAXParentAttribute, runtime: runtime.ax) else { return false }
            cursor = parent
        }
        return false
    }

    /// The only selected track header and its row, or nil when no row, several rows, or any row
    /// whose selection did not read.
    private static func exclusivelySelectedRow(runtime: Runtime) -> (index: Int, header: AXUIElement)? {
        guard let selected = selectedRows(runtime: runtime), selected.count == 1 else { return nil }
        return selected[0]
    }

    /// Every selected track header with its row, or nil when the selection of any row did not read.
    private static func selectedRows(runtime: Runtime) -> [(index: Int, header: AXUIElement)]? {
        if TrackRailSession.command != nil {
            guard let rail = AccessibilityChannel.ToggleSelection(runtime: runtime) else { return nil }
            return rail.headers.indices.filter { rail.selected[$0] }.map { ($0, rail.headers[$0]) }
        }
        let headers = allTrackHeaders(runtime: runtime)
        let states = headers.map { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) }
        guard !headers.isEmpty, !states.contains(where: { $0 == nil }) else { return nil }
        return headers.indices.filter { states[$0] == true }.map { ($0, headers[$0]) }
    }

    /// True when the retained `header` is still row `index` and the only selected row, polled for
    /// up to ~600 ms.
    private static func waitForExclusiveSelection(of header: AXUIElement, at index: Int, runtime: Runtime) -> Bool {
        ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
            // Negative samples do not authorize anything. Renew precedence
            // before accepting a positive sample.
            if TrackRailSession.command != nil {
                let values = AXHelpers.getNonHelpAttributes(header, [kAXRoleAttribute, kAXSelectedAttribute] as [String],
                    runtime: runtime.ax, permittingRead: { !AXHelpers.walkStopped })
                guard case .success(let role as String) = values[0], role == kAXLayoutItemRole as String,
                      case .success(let value) = values[1], AXValueExtractors.selectedState(value) == true else { return false }
            }
            if let row = TrackRailSession.fresh({ exclusivelySelectedRow(runtime: runtime) }),
               row.index == index, CFEqual(row.header, header) {
                return true
            }
            return false
        }
    }

    private enum MixerSelectionOutcome: Equatable {
        /// The retained header is the only selected row and the Mixer's selected child is the
        /// written strip.
        case selected
        /// Nothing was written to the Mixer. The reason names the evidence that did not hold.
        case refused(String)
        /// A strip was written and the retained header did not settle as the only selected row.
        case unsettled
        /// The strip write was refused or ignored and the selection is still what it was before:
        /// nothing changed, so nothing needs to be restored.
        case unsettledUnchanged
        /// The caller's permission did not hold at a write boundary; nothing was written there.
        case custodyLost
    }

    /// Select a track on Logic 13 by writing the main Mixer's `AXSelectedChildren`.
    ///
    /// No Mixer strip identifies its track: a strip and a track header share no identifier or
    /// linked element (Logic 13.0 (7801), full attribute dump). The strip for a header is known only
    /// from how Logic lays the Mixer out, so the route writes only when that layout is established
    /// for the whole Mixer, and refuses with zero Mixer writes otherwise
    /// (`docs/observations/2026-11-28-logic13-track-select-mixer-strip.json`, measured on the
    /// standard fixture):
    ///
    /// - The Mixer is in Tracks view. In Tracks view the strips were the tracks' strips in header
    ///   order, then Stereo Out and Master. In All view Logic put Preview between the audio and
    ///   instrument strips and Click after them, so a row's ordinal named another channel.
    ///   Public tracks.select can instead challenge a #2012 candidate in explicit All view and
    ///   must see the retained header and the selected child agree before claiming selection.
    /// - No type filter is off. With Audio off in Tracks view the audio strips left the Mixer and
    ///   every later strip moved up.
    /// - With Hide view confirmed off, use the same exclusive header and strip
    ///   challenge as All, since some strips can have no visible header.
    /// - Otherwise the strips at the header rows are the tracks' own: every header's name equals the name
    ///   field of the strip at its row, for every row. This counts the track strips; it is not a
    ///   lookup by name, and a single disagreement anywhere refuses.
    /// - Normally the selected strips match the selected headers. Undo can restore a different
    ///   set of strips. Then require a complete layout and a unique name for the strip written.
    ///
    /// At the write it renews the strip, both retained headers and the caller's permission, with
    /// no AX read in between. Afterwards the retained header must be the only selected row.
    /// A strip write selects both views even when the Mixer highlight lags. Anything
    /// else is `.unsettled`, a failure the caller keeps; the original strips are written back once.
    ///
    /// The route runs with AXHelp reads disabled: a Help read in the tracks area ends an inline
    /// rename (`docs/observations/2026-10-02-ko-KR-reading-axhelp-in-the-tracks-area-ends-an-inline-rename.json`).
    private static func selectViaMixerStrip(
        header: AXUIElement, index: Int, runtime: Runtime, associateAll: Bool,
        permitted: (Int?) -> Bool, willWrite: (() -> Void)?, onRestore: ((String) -> Void)?, onOtherOwner: ((Int) -> Void)?, onFocusDetour: (() -> Void)?
    ) -> MixerSelectionOutcome {
        AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { false })) {
            selectViaMixerStripWithoutHelp(header: header, index: index, runtime: runtime, associateAll: associateAll,
                                           permitted: permitted, willWrite: willWrite, onRestore: onRestore, onOtherOwner: onOtherOwner, onFocusDetour: onFocusDetour)
        }
    }

    private static func selectViaMixerStripWithoutHelp(
        header: AXUIElement, index: Int, runtime: Runtime, associateAll: Bool,
        permitted: (Int?) -> Bool, willWrite: (() -> Void)?, onRestore: ((String) -> Void)?, onOtherOwner: ((Int) -> Void)?, onFocusDetour: (() -> Void)?,
        anchor: (index: Int, header: AXUIElement, binding: AXMixerStripBinding.Binding)? = nil
    ) -> MixerSelectionOutcome {
        // One track or several may be selected: several are ordinary use, and the write below replaces them all.
        guard let original = selectedRows(runtime: runtime), !original.isEmpty else {
            return .refused("selection_unreadable")
        }
        guard case .found(let window) = arrangeWindowRead(runtime: runtime),
              case .success(.some(let document)) = projectPickerDocumentRead(window, runtime: runtime),
              case .found(let mixer) = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime),
              AXHelpers.isAttributeSettable(mixer, kAXSelectedChildrenAttribute, runtime: runtime.ax) == true,
              let census = mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips else {
            return .refused("mixer_unavailable")
        }
        // Two headers may share one strip. Only Tracks view needs rail ordinals.
        let hasOrdinals = census.indices.contains(index) && original.allSatisfy({ census.indices.contains($0.index) })
        let hideOff = anchor == nil && hiddenTrackViewRead(headers: allTrackHeaders(runtime: runtime),
            in: window, runtime: runtime)?.shown == false
        guard hasOrdinals || associateAll || hideOff else { return .refused("mixer_selected_child_not_at_selected_row") }
        let originalChildren = hasOrdinals ? original.map { census[$0.index] } : []
        /// Whether the Mixer's selected children are exactly `strips`.
        func mixerHolds(_ strips: [AXUIElement], in current: [AXUIElement]? = nil) -> Bool {
            if strips.count == 1 {
                guard case .observed(let child) = AXMixerStripBinding.selectedChildRead(
                    of: mixer, census: current ?? census, runtime: runtime.ax) else { return false }
                return CFEqual(child, strips[0])
            }
            guard let now: [AXUIElement] = AXHelpers.getAttribute(
                mixer, kAXSelectedChildrenAttribute as String, runtime: runtime.ax), now.count == strips.count else { return false }
            return strips.allSatisfy { strip in now.contains { CFEqual($0, strip) } }
        }
        let aligned = hasOrdinals && mixerHolds(originalChildren)
        // Undo may leave additional Mixer strips selected independently of Arrange.
        let originalMixer: [AXUIElement]? = aligned ? originalChildren : AXHelpers.getAttribute(
            mixer, kAXSelectedChildrenAttribute as String, runtime: runtime.ax)
        if let anchor {
            guard aligned, original.count == 1, original[0].index == anchor.index,
                  CFEqual(original[0].header, anchor.header), CFEqual(window, anchor.binding.window),
                  CFEqual(mixer, anchor.binding.mixer), document.utf8.elementsEqual(anchor.binding.document.utf8)
            else { return .custodyLost }
        }
        // Custody and settlement are deciding reads: one resolution of the rail, as discovery
        // finds it now, answers every row asked about in one call.
        func rowsHeld(_ checks: [(row: Int, element: AXUIElement)]) -> Bool {
            let rows = TrackRailSession.fresh { allTrackHeaders(runtime: runtime) }
            return checks.allSatisfy { check in
                rows.indices.contains(check.row) && CFEqual(rows[check.row], check.element)
            }
        }
        var uniqueRows: [Int: AXUIElement] = [:]
        var allNames: [String] = [], allLabels: [String] = []
        var inAllView = false
        func collect(_ names: [String], _ labels: [String], _ all: Bool) {
            allNames = names
            allLabels = labels
            inAllView = all
        }
        // Hide off does not imply displacement. Keep a proven Tracks layout
        // (including twins), and the normal All-view header fallback.
        var usedFilteredLayout = false
        if let layout = checkedMixerLayout(mixer: mixer, census: census, runtime: runtime,
                requireUniqueMapping: !aligned || anchor != nil, allowAll: false,
                selectionRows: { uniqueRows = $0 }, associate: associateAll ? collect : nil) {
            guard hideOff, layout == "mixer_strips_differ_from_track_headers" || layout == "mixer_not_in_tracks_view"
            else { return .refused(layout) }
            if let reason = checkedMixerLayout(mixer: mixer, census: census, runtime: runtime,
                requireUniqueMapping: false, allowAll: false, selectionRows: nil, associate: collect, filtered: true) {
                return .refused(reason)
            }
            usedFilteredLayout = true
        }
        if !allNames.isEmpty {
            let publicAll = !usedFilteredLayout && associateAll
            let filtered = hideOff
            // All and a filtered rail can both shift strip ordinals.
            let retained = [(index, header)] + original.map { ($0.index, $0.header) }
            func candidate(_ row: Int, in strips: [AXUIElement]) -> Int? {
                AccessibilityChannel.HeldSelectionAssociation.allViewCandidate(
                    index: row, tracks: allNames, strips: allLabels, input: { i in
                        switch inputSlotReading(in: strips[i], runtime: runtime.ax) {
                        case .noSlot: return .init(state: .noSlot, source: nil)
                        case .source(let label): return .init(state: .observedSource, source: label)
                        case .unreadable: return nil
                        }
                    })
            }
            func matches(_ row: Int) -> [Int] {
                guard allNames.indices.contains(row), !allNames[row].isEmpty else { return [] }
                let hits = allLabels.indices.filter { allLabels[$0] == allNames[row] }
                return hits.count <= 4 ? hits : []
            }
            let sourceHint = original.count == 1 ? candidate(original[0].index, in: census) : nil
            func originalPosition() -> Int? {
                guard original.count == 1 else { return nil }
                if let sourceHint { return sourceHint }
                guard let originalMixer, originalMixer.count == 1 else { return nil }
                return matches(original[0].index).first { CFEqual(census[$0], originalMixer[0]) }
            }
            func sourceHeld(_ row: Int, _ position: Int, in strips: [AXUIElement]) -> Bool {
                guard allNames.indices.contains(row), strips.indices.contains(position) else { return false }
                if sourceHint != nil { return candidate(row, in: strips) == position }
                return matches(row).contains(position) && CFEqual(strips[position], census[position])
            }
            let source = originalPosition()
            func held(_ strips: [AXUIElement], _ position: Int) -> Bool {
                AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: strips[position], document: document)
                    .currentIndex(runtime: runtime) == position
            }
            func challengeNamesakes() -> MixerSelectionOutcome {
                guard let source, let start = original.first, let originalMixer, originalMixer.count == 1,
                      CFEqual(originalMixer[0], census[source]), let pid = runtime.logicProPID(),
                      let baseline = AccessibilityChannel.ToggleSelection(runtime: runtime),
                      baseline.headers.count == allNames.count, baseline.headers.indices.contains(index),
                      CFEqual(baseline.headers[index], header), CFEqual(baseline.headers[start.index], start.header)
                else { return .refused("filtered_inverse_unverified") }
                let scope = TrackRungMemory.Scope(pid: pid, document: document)
                let layout = TrackRungMemory.Layout(window: window, mixer: mixer, headers: baseline.headers,
                    strips: census, names: allNames, labels: allLabels, all: inAllView, filtered: filtered)
                let hint = runtime.rungMemory.strip(for: index, in: scope, layout: layout)
                var order = matches(index)
                if let hint, let offset = order.firstIndex(of: hint) { order.swapAt(0, offset) }

                // One complete rail and strip census per decision. A changed child alone
                // (a hidden track or return) never identifies the preceding header.
                func owns(_ row: Int, _ position: Int, sample: AccessibilityChannel.ToggleSelection? = nil) -> Bool {
                    var same = false
                    let binding = AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: census[position], document: document)
                    guard case .index(let live) = binding.liveIndex(runtime: runtime, matching: census), live == position,
                          let rail = sample ?? AccessibilityChannel.ToggleSelection(runtime: runtime),
                          CFEqual(rail.rail, baseline.rail), baseline.headers.elementsEqual(rail.headers, by: { CFEqual($0, $1) }),
                          rail.selected == rail.headers.indices.map({ $0 == row }),
                          !filtered || hiddenTrackViewRead(headers: rail.headers, in: window, runtime: runtime)?.shown == false,
                          checkedMixerLayout(mixer: mixer, census: census, runtime: runtime, requireUniqueMapping: false,
                              allowAll: false, selectionRows: nil, associate: { same = $0 == allNames && $1 == allLabels && $2 == inAllView },
                              filtered: filtered, heldHeaders: rail.headers) == nil, same else { return false }
                    return mixerHolds([census[position]])
                }
                var current = start.index, child = source
                func move(_ position: Int) -> Bool {
                    guard owns(current, child), permitted(current == start.index ? nil : current) else { return false }
                    willWrite?()
                    _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [census[position]] as CFArray, runtime: runtime.ax)
                    var sample: AccessibilityChannel.ToggleSelection?
                    var owner: Int?
                    let settled = ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
                        sample = AccessibilityChannel.ToggleSelection(runtime: runtime)
                        owner = nil
                        guard let rail = sample, let row = rail.selected.firstIndex(of: true),
                              rail.selected.filter({ $0 }).count == 1, baseline.headers.indices.contains(row),
                              CFEqual(rail.headers[row], baseline.headers[row]),
                              row == current || allNames[row] == allLabels[position] else { return true }
                        owner = row
                        return row != current && mixerHolds([census[position]])
                    }
                    guard let owner, let sample else { return false }
                    if !settled && owner == current && mixerHolds([census[child]]) {
                        return owns(current, child, sample: sample)
                    }
                    guard owns(owner, position, sample: sample) else { return false }
                    if owner != current {
                        runtime.rungMemory.strip(for: owner, in: scope, layout: layout, observed: position)
                    }
                    current = owner
                    child = position
                    return true
                }
                // Re-selecting an already held shared child cannot reveal its owner.
                // Establish a different baseline before asking for that child again.
                if start.index == index || order == [source] {
                    if start.index == index, hint == source, owns(index, source), permitted(nil) { return .selected }
                    guard runtime.rungMemory.strip(for: start.index, in: scope, layout: layout) == source else {
                        return .refused("filtered_inverse_unverified")
                    }
                    guard let peer = allNames.indices.first(where: { i in allNames[i] != allNames[index] && matches(i).count == 1
                        && allNames.filter({ $0 == allNames[i] }).count == 1 }),
                          let away = matches(peer).first else { return .refused("filtered_header_transition_unverified") }
                    guard move(away) else { return .unsettled }
                    order = [source] + order.filter { $0 != source }
                }
                var other: Int?
                for position in order where current != index {
                    let prior = current
                    guard move(position) else { return .unsettled }
                    if current == index { return .selected }
                    if current != prior { other = current }
                }
                if let other { onOtherOwner?(other) }
                if current != start.index || child != source {
                    guard move(source) else { onRestore?("restore_unconfirmed"); return .unsettled }
                }
                onRestore?(current == start.index && child == source && owns(start.index, source) ? "restored" : "restore_unconfirmed")
                return .unsettled
            }
            let destinationHint = candidate(index, in: census)
            // Public All retains its guarded header press for a unique header
            // named like a return. That action cannot distinguish twin headers.
            let twins = allNames.indices.contains(index) && allNames.filter { $0 == allNames[index] }.count > 1
            if destinationHint == nil, twins || !publicAll, !matches(index).isEmpty {
                return challengeNamesakes()
            }
            guard let destination = destinationHint else {
                return .refused(publicAll ? "mixer_not_in_tracks_view" : "filtered_strip_candidate_unverified")
            }
            func renewed() -> [AXUIElement]? {
                var same = false
                guard let now = mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips,
                      !filtered || hiddenTrackViewRead(headers: allTrackHeaders(runtime: runtime), in: window, runtime: runtime)?.shown == false,
                      checkedMixerLayout(mixer: mixer, census: now, runtime: runtime, requireUniqueMapping: false,
                          allowAll: false, selectionRows: nil, associate: { same = $0 == allNames && $1 == allLabels && $2 == inAllView }, filtered: filtered) == nil,
                      same, candidate(index, in: now) == destination, rowsHeld(retained) else { return nil }
                return now
            }
            var stayedOnSource = original.count == 1 && original[0].index != index
            func landed(_ row: Int, _ element: AXUIElement, _ position: Int) -> Bool {
                ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
                    TrackRailSession.fresh {
                        guard let selected = selectedRows(runtime: runtime), selected.count == 1 else {
                            stayedOnSource = false
                            return false
                        }
                        if !CFEqual(selected[0].header, original[0].header) { stayedOnSource = false }
                        guard selected[0].index == row, CFEqual(selected[0].header, element),
                              let now = renewed(), held(now, position) else { return false }
                        return mixerHolds([now[position]], in: now)
                    }
                }
            }
            guard !filtered || original.map(\.index) != [index] ||
                  originalMixer?.contains(where: { CFEqual($0, census[destination]) }) == true else {
                return .refused("filtered_header_transition_unverified")
            }
            guard !filtered || TrackRailSession.fresh({
                guard let rows = selectedRows(runtime: runtime), let originalMixer,
                      rows.map(\.index) == original.map(\.index), mixerHolds(originalMixer),
                      let current = renewed() else { return false }
                return current.elementsEqual(census, by: { CFEqual($0, $1) })
            }), held(census, destination), rowsHeld(retained), permitted(nil) else { return .custodyLost }
            if original.map(\.index) == [index] && mixerHolds([census[destination]]) { return .selected }
            guard permitted(nil) else { return .custodyLost }
            willWrite?()
            _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [census[destination]] as CFArray, runtime: runtime.ax)
            if landed(index, header, destination) { return .selected }
            // Restore only while the attempted strip is still selected in this project.
            guard let source, let start = original.first,
                  let now = TrackRailSession.fresh({ renewed() }), sourceHeld(start.index, source, in: now),
                  !filtered || (originalMixer?.count == 1 && originalMixer.map { CFEqual($0[0], census[source]) } == true
                      && exclusivelySelectedRow(runtime: runtime).map { CFEqual($0.header, start.header) } == true),
                  mixerHolds([now[destination]], in: now),
                  held(now, source), permitted(nil) else { return .unsettled }
            willWrite?()
            _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [now[source]] as CFArray, runtime: runtime.ax)
            // Undo can leave focus on the target. A verified return to the
            // source is the one permitted detour, never retry after rail drift.
            let detour = filtered && stayedOnSource &&
                ControlSelection.focusDetour(original: original.map(\.index), target: index) == start.index
            guard landed(start.index, start.header, source) else {
                onRestore?("restore_unconfirmed")
                return .unsettled
            }
            if detour, let fresh = TrackRailSession.fresh({ renewed() }),
               sourceHeld(start.index, source, in: fresh), mixerHolds([fresh[source]], in: fresh),
               held(fresh, destination), exclusivelySelectedRow(runtime: runtime).map({ CFEqual($0.header, start.header) }) == true,
               permitted(nil) {
                onFocusDetour?()
                willWrite?()
                _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [fresh[destination]] as CFArray, runtime: runtime.ax)
                if landed(index, header, destination) { return .selected }
                guard let end = TrackRailSession.fresh({ renewed() }), sourceHeld(start.index, source, in: end),
                      mixerHolds([end[destination]], in: end), held(end, source),
                      exclusivelySelectedRow(runtime: runtime).map({ CFEqual($0.header, start.header) }) == true,
                      permitted(nil) else { return .unsettled }
                willWrite?()
                _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [end[source]] as CFArray, runtime: runtime.ax)
                onRestore?(landed(start.index, start.header, source) ? "restored" : "restore_unconfirmed")
            } else { onRestore?("restored") }
            return .unsettled
        }
        guard hasOrdinals else { return .refused("mixer_selected_child_not_at_selected_row") }
        if let anchor, uniqueRows[anchor.index].map({ CFEqual($0, anchor.header) }) != true {
            return .custodyLost
        }
        if aligned && original.map(\.index) == [index] {
            return permitted(nil) ? .selected : .custodyLost
        }
        let sources = originalChildren.map { AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: $0, document: document) }
        func sourcesHeld() -> Bool {
            zip(sources, original).allSatisfy { $0.currentIndex(runtime: runtime) == $1.index }
        }
        let candidate = AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: census[index], document: document)
        func settled(_ rows: [(index: Int, header: AXUIElement)]) -> Bool {
            // Undo can leave the Mixer highlight stale. Require the unfiltered rail here
            // so a peer whose role stopped reading cannot disappear from the proof.
            if !aligned {
                guard let rail = TrackRailSession.fresh({ getTrackHeaders(runtime: runtime) }),
                      case .success(let peers) = AXHelpers.childrenResult(rail, runtime: runtime.ax),
                      rows.allSatisfy({ peers.indices.contains($0.index) && CFEqual(peers[$0.index], $0.header) })
                else { return false }
                return peers.enumerated().allSatisfy { offset, peer in
                    AXHelpers.getRole(peer, runtime: runtime.ax) == kAXLayoutItemRole as String &&
                    AXValueExtractors.extractSelectedState(peer, runtime: runtime.ax) == rows.contains(where: { $0.index == offset })
                }
            }
            guard let selected = TrackRailSession.fresh({ selectedRows(runtime: runtime) }),
                  selected.count == rows.count,
                  zip(selected, rows).allSatisfy({ $0.index == $1.index && CFEqual($0.header, $1.header) }) else { return false }
            return true
        }
        // A failed intermediate selection is terminal. Only restore retained
        // headers whose current strips are still proven, and verify both views.
        func restoreOriginal() -> MixerSelectionOutcome {
            guard anchor == nil else { return .unsettled }
            return TrackRailSession.fresh {
                guard let now = mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips,
                      original.allSatisfy({ now.indices.contains($0.index) }),
                      let current = selectedRows(runtime: runtime), !current.isEmpty,
                      current.allSatisfy({ now.indices.contains($0.index) }) else {
                    onRestore?("selection_unreadable")
                    return .unsettled
                }
                let matches = mixerHolds(current.map { now[$0.index] }, in: now)
                var proven: [Int: AXUIElement] = [:]
                let refusal = checkedMixerLayout(mixer: mixer, census: now, runtime: runtime,
                    requireUniqueMapping: !matches || !aligned, allowAll: false, selectionRows: { proven = $0 })
                let strips = original.map { now[$0.index] }
                guard refusal == nil, matches || original.allSatisfy({ row in
                    proven[row.index].map { CFEqual($0, row.header) } == true
                }), zip(original, strips).allSatisfy({ row, strip in
                    AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: strip, document: document)
                        .currentIndex(runtime: runtime) == row.index
                }), rowsHeld(original.map { ($0.index, $0.header) }), permitted(nil) else {
                    onRestore?(refusal ?? "original_strips_unproven")
                    return .unsettled
                }
                willWrite?()
                _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, strips as CFArray, runtime: runtime.ax)
                let restored = ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
                    settled(original) && mixerHolds(strips, in: now)
                }
                if restored, let originalMixer {
                    let sameMembers = originalMixer.count == strips.count && strips.allSatisfy { strip in
                        originalMixer.contains { CFEqual($0, strip) }
                    }
                    onRestore?(sameMembers ? "restored" : "rail_restored_mixer_changed")
                } else {
                    onRestore?("restore_unconfirmed")
                }
                return .unsettled
            }
        }
        if !aligned, let unique = uniqueRows[index], !CFEqual(unique, header) {
            return .refused("mixer_or_header_changed_before_write")
        }
        if !aligned, uniqueRows[index] == nil {
            guard let other = uniqueRows.keys.min(), let otherHeader = uniqueRows[other] else {
                return .refused("mixer_names_not_unique")
            }
            let bridge = AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: census[other], document: document)
            guard bridge.currentIndex(runtime: runtime) == other, sourcesHeld(),
                  rowsHeld([(other, otherHeader), (index, header)] + original.map { ($0.index, $0.header) }),
                  permitted(nil) else { return .custodyLost }
            onFocusDetour?()
            willWrite?()
            _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [bridge.strip] as CFArray, runtime: runtime.ax)
            let ready = ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
                guard settled([(other, otherHeader)]),
                      let now = mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips,
                      now.indices.contains(other) else { return false }
                return mixerHolds([now[other]], in: now)
            }
            guard ready else { return restoreOriginal() }
            // The first write can rebuild strips. Re-enter only with a fresh,
            // aligned singleton in the same document, never another detour.
            let result = TrackRailSession.fresh {
                selectViaMixerStripWithoutHelp(header: header, index: index, runtime: runtime, associateAll: false, permitted: permitted,
                    willWrite: willWrite, onRestore: onRestore, onOtherOwner: onOtherOwner, onFocusDetour: onFocusDetour,
                    anchor: (other, otherHeader, bridge))
            }
            return result == .selected ? .selected : restoreOriginal()
        }
        let alreadyOnStrip = !aligned && mixerHolds([candidate.strip])
        // The last AX reads before the setter renew every custody the write depends on. The
        // caller's permission is asked after them, with no read in between.
        guard candidate.currentIndex(runtime: runtime) == index,
              sourcesHeld(),
              rowsHeld([(index, header)] + original.map { ($0.index, $0.header) }) else {
            return .refused("mixer_or_header_changed_before_write")
        }
        guard permitted(nil) else { return .custodyLost }
        willWrite?()
        let accepted = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [candidate.strip] as CFArray,
                                              runtime: runtime.ax)
        // An unchanged rail can only attest to an actual same-strip write.
        if original.map(\.index) == [index], !accepted && !mixerHolds([candidate.strip]) { return .unsettled }
        var unchanged = false
        // Any sample that shows the selection anywhere but where it started, or that does not read,
        // is movement: a selection that went to a third row and came back is not "nothing moved".
        var sawMovement = false
        // Keep the final 100 ms of the existing settle for the return press.
        let start = ContinuousClock.now
        var detoured = false
        var stopped = false
        let landed = ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
            if settled([(index, header)]) {
                return original.map(\.index) != [index] || mixerHolds([candidate.strip])
            }
            if detoured { return false }
            unchanged = settled(original)
            if !unchanged { sawMovement = true }
            guard anchor == nil, !sawMovement, !alreadyOnStrip, start.duration(to: .now) >= .milliseconds(500),
                  let other = ControlSelection.focusDetour(original: original.map(\.index), target: index),
                  let otherRow = original.first(where: { $0.index == other }),
                  aligned || uniqueRows[other] != nil,
                  mixerHolds([candidate.strip]) else { return false }
            func held() -> Bool {
                candidate.currentIndex(runtime: runtime) == index && sourcesHeld()
                    && rowsHeld([(index, header)] + original.map { ($0.index, $0.header) })
            }
            guard held(), settled(original), permitted(nil) else { stopped = true; return true }
            detoured = true
            onFocusDetour?()
            willWrite?()
            _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [census[other]] as CFArray, runtime: runtime.ax)
            guard held(), mixerHolds([census[other]]), settled([otherRow]),
                  permitted(nil) else { stopped = true; return true }
            willWrite?()
            _ = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, [candidate.strip] as CFArray, runtime: runtime.ax)
            return settled([(index, header)])
        }
        if stopped { return .unsettled }
        if landed { return .selected }
        if detoured { return .unsettled }
        // Nothing moved at any sample: there is nothing to restore and the selection is as it was.
        if unchanged, !sawMovement { return .unsettledUnchanged }
        // It moved and came back: the selection is where it started, so nothing is restored, and
        // the write is not repeated by any rung.
        if unchanged { return .unsettled }
        // From here the answer is `.unsettled` whatever the restore does: the requested header
        // did not settle, so no caller may read the row back as selected.
        return restoreOriginal()
    }

    /// Nil when the Mixer's layout establishes that strip `i` is header row `i`'s, for every row;
    /// otherwise the reason it does not. Read by role, position and state; a title is only a
    /// cross-check against the shipped ten-locale labels.
    // Recheck both exclusive selections for a control whose visible rail omits hidden tracks.
    static func filteredMixerTargets(_ index: Int, mixer: ControlSelection.Mixer, runtime: Runtime) -> Bool {
        guard let document = mixer.document, mixer.selected.count == 1, let position = mixer.selected.first else { return false }
        let headers = allTrackHeaders(runtime: runtime)
        guard headers.indices.contains(index) else { return false }
        let filtered = hiddenTrackViewRead(headers: headers, in: mixer.window, runtime: runtime)?.shown == false
        let memory = runtime.rungMemory
        guard filtered || memory.hasStripHint(for: index) else { return false }
        var nominated: Int?
        guard checkedMixerLayout(mixer: mixer.owner, census: mixer.strips, runtime: runtime,
            requireUniqueMapping: false, allowAll: false, selectionRows: nil, associate: { names, labels, all in
                if filtered {
                    nominated = AccessibilityChannel.HeldSelectionAssociation.allViewCandidate(
                        index: index, tracks: names, strips: labels, input: { _ in nil })
                }
                if nominated == nil, let pid = runtime.logicProPID() {
                    let layout = TrackRungMemory.Layout(window: mixer.window, mixer: mixer.owner, headers: headers,
                        strips: mixer.strips, names: names, labels: labels, all: all, filtered: filtered)
                    nominated = memory.strip(for: index, in: .init(pid: pid, document: document), layout: layout)
                }
            }, filtered: filtered, heldHeaders: headers) == nil, nominated == position,
            let row = exclusivelySelectedRow(runtime: runtime), row.index == index, CFEqual(row.header, headers[index]),
            let now = ControlSelection.Mixer.read(runtime), now.document == mixer.document,
            CFEqual(now.window, mixer.window), CFEqual(now.owner, mixer.owner), now.selected == [position],
            now.strips.elementsEqual(mixer.strips, by: { CFEqual($0, $1) }) else { return false }
        return true
    }

    static func mixerTrackLayoutRefusal(
        mixer: AXUIElement, census: [AXUIElement], runtime: Runtime, requireUniqueMapping: Bool = false, allowAll: Bool = false
    ) -> String? {
        checkedMixerLayout(mixer: mixer, census: census, runtime: runtime,
                           requireUniqueMapping: requireUniqueMapping, allowAll: allowAll, selectionRows: nil)
    }

    private static func checkedMixerLayout(
        mixer: AXUIElement, census: [AXUIElement], runtime: Runtime, requireUniqueMapping: Bool, allowAll: Bool,
        selectionRows: (([Int: AXUIElement]) -> Void)?,
        associate: (([String], [String], Bool) -> Void)? = nil, filtered: Bool = false, heldHeaders: [AXUIElement]? = nil
    ) -> String? {
        let ax = runtime.ax
        func string(_ element: AXUIElement, _ attribute: String) -> String? {
            guard case .success(.some(let value)) = AXHelpers.getAttributeResult(element, attribute, runtime: ax)
                    as Result<AnyObject?, AXHelpers.AXStatusError>,
                  CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
            return value as? String
        }
        func flag(_ element: AXUIElement) -> Bool? {
            guard case .success(.some(let value)) = AXHelpers.getAttributeResult(element, kAXValueAttribute as String,
                    runtime: ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                  let number = value as? NSNumber else { return nil }
            switch number.doubleValue { case 0: return false; case 1: return true; default: return nil }
        }
        func children(_ element: AXUIElement) -> [AXUIElement]? {
            guard case .success(let values) = AXHelpers.childrenResult(element, runtime: ax) else { return nil }
            return values
        }
        func role(_ element: AXUIElement) -> String? { string(element, kAXRoleAttribute as String) }
        // The Mixer's own toolbar is its sibling under one owner (Logic 13.0: an AXGroup holding the
        // mode AXRadioGroup and the eight type-filter checkboxes, next to the strip area).
        guard let owner: AXUIElement = AXHelpers.getAttribute(mixer, kAXParentAttribute as String, runtime: ax),
              let siblings = children(owner), siblings.contains(where: { CFEqual($0, mixer) }) else {
            return "mixer_view_unread"
        }
        var controls: [AXUIElement] = []
        for sibling in siblings where !CFEqual(sibling, mixer) {
            guard let siblingRole = role(sibling) else { return "mixer_view_unread" }
            guard siblingRole == kAXGroupRole as String else { continue }
            guard let inner = children(sibling) else { return "mixer_view_unread" }
            controls.append(contentsOf: inner)
        }
        var hasMenu = false
        let modeLabels = [AXLocalePolicy.mixerPresentationSingle, AXLocalePolicy.mixerPresentationTracks,
                          AXLocalePolicy.mixerPresentationAll]
        var otherRadioGroups = 0
        var modeGroups: [[AXUIElement]] = []
        var filterGroups: [[AXUIElement]] = []
        for control in controls {
            guard let controlRole = role(control) else { return "mixer_view_unread" }
            if controlRole == kAXMenuButtonRole as String { hasMenu = true }
            guard controlRole == kAXRadioGroupRole as String || controlRole == kAXGroupRole as String else { continue }
            guard let members = children(control) else { return "mixer_view_unread" }
            let roles = members.map(role)
            if controlRole == kAXRadioGroupRole as String {
                // LB-189: the unnamed width pair is independent of Single/Tracks/All.
                // A partial group naming any view must still fail the complete check.
                guard members.count == 3 || members.contains(where: { member in
                    let label = string(member, kAXDescriptionAttribute as String)
                    return modeLabels.contains(where: { $0.containsNormalized(label) })
                }) else {
                    otherRadioGroups += 1
                    continue
                }
                guard members.count == 3, roles.allSatisfy({ $0 == kAXRadioButtonRole as String }) else { return "mixer_view_unread" }
                modeGroups.append(members)
            }
            if controlRole == kAXGroupRole as String,
               members.count == 8 || roles.contains(kAXCheckBoxRole as String) {
                guard members.count == 8, roles.allSatisfy({ $0 == kAXCheckBoxRole as String })
                else { return "mixer_type_filters_unread" }
                filterGroups.append(members)
            }
        }
        // Logic can fold just the filters beside the Inspector, or both groups beside
        // the Browser. Check every visible group and require unique names if either folds.
        var explicitAll = false
        var visibleMode: String?
        let folded = modeGroups.isEmpty || filterGroups.isEmpty
        if modeGroups.isEmpty {
            // LB-162: one unnamed width pair can remain beside the folded
            // menu. A second group could be an incomplete view selector.
            guard hasMenu, otherRadioGroups <= 1 else { return "mixer_view_unread" }
        } else {
            guard modeGroups.count == 1, let modes = modeGroups.first else { return "mixer_view_unread" }
            let selected = modes.map(flag)
            guard selected.allSatisfy({ $0 != nil }), selected.filter({ $0 == true }).count == 1,
                  zip(modes, modeLabels).allSatisfy({ $1.containsNormalized(string($0, kAXDescriptionAttribute as String)) })
            else { return "mixer_view_unread" }
            visibleMode = selected[1] == true ? "tracks" : (selected[2] == true ? "all" : "single")
            explicitAll = selected[2] == true && associate != nil
            guard explicitAll || selected[1] == true || (allowAll && requireUniqueMapping && selected[2] == true)
            else { return "mixer_not_in_tracks_view" }
        }
        if filterGroups.isEmpty {
            guard hasMenu else { return "mixer_type_filters_unread" }
        } else {
            guard filterGroups.count == 1, let filters = filterGroups.first else { return "mixer_type_filters_unread" }
            let filterValues = filters.map(flag)
            guard filterValues.allSatisfy({ $0 != nil }) else { return "mixer_type_filters_unread" }
            guard filterValues.allSatisfy({ $0 == true }) else { return "mixer_type_filter_off" }
        }
        // The legacy ID-bound Mixer is a direct window child. Its unnamed sibling
        // menu is not a folded Logic 13 toolbar. Require a complete name bijection.
        let legacy = modeGroups.isEmpty && filterGroups.isEmpty && otherRadioGroups == 0
            && role(owner) == kAXWindowRole as String && role(mixer) == kAXGroupRole as String
            && string(mixer, kAXIdentifierAttribute as String) == AXLocalePolicy.controlBarMixerToggle.canonical
            && !siblings.contains(where: { AXLocalePolicy.mixerNamedElement.containsNormalized(string($0, kAXDescriptionAttribute as String)) })
        if folded && !legacy {
            // An unused type can be off without changing a single visible strip.
            // Read the marks before the deciding header/strip association.
            let bars = siblings.filter { role($0) == kAXGroupRole as String &&
                AXLocalePolicy.mixerNamedElement.containsNormalized(string($0, kAXDescriptionAttribute as String)) }
            guard bars.count == 1, let bar = bars.first, let buttons = children(bar)?.filter({
                role($0) == kAXMenuButtonRole as String && (string($0, kAXTitleAttribute as String) ?? "").isEmpty
                    && (string($0, kAXDescriptionAttribute as String) ?? "").isEmpty
            }), buttons.count == 1, let button = buttons.first else { return "mixer_view_unread" }
            let hosts = [button, bar, owner, mixer]
            guard let state = AccessibilityChannel.MixerView.selectionState(
                button: button, hosts: hosts, visibleMode: visibleMode, ax: ax
            ) else { return "mixer_type_filters_unread" }
            explicitAll = state.mode == "all" && associate != nil
            guard state.mode == "tracks" || (state.mode == "all" && (explicitAll || (allowAll && requireUniqueMapping)))
            else { return "mixer_not_in_tracks_view" }
            guard state.types.values.allSatisfy({ $0 }) else { return "mixer_type_filter_off" }
        }
        // Every header's strip: the strip at its row carries its name in its own name field.
        let headers = heldHeaders ?? allTrackHeaders(runtime: runtime)
        guard !headers.isEmpty, explicitAll || filtered || census.count >= headers.count else { return "mixer_strips_differ_from_track_headers" }
        func firstText(_ element: AXUIElement, _ attribute: String) -> String? {
            guard let fields = children(element) else { return nil }
            if TrackRailSession.command == nil || ax.attributeValuesResult == nil {
                return fields.first { role($0) == kAXTextFieldRole as String }.flatMap { string($0, attribute) }
            }
            for field in fields {
                let values = AXHelpers.getNonHelpAttributes(field, [kAXRoleAttribute as String, attribute],
                    runtime: ax, permittingRead: { !AXHelpers.walkStopped })
                guard case .success(let role as String) = values[0] else { return nil }
                if role == kAXTextFieldRole as String {
                    guard case .success(let name as String) = values[1] else { return nil }
                    return name
                }
            }
            return nil
        }
        if legacy {
            guard !filtered, census.count == headers.count,
                  let rail = getTrackHeaders(runtime: runtime), let raw = children(rail),
                  raw.elementsEqual(headers, by: { CFEqual($0, $1) }) else { return "mixer_strips_differ_from_track_headers" }
        }
        if explicitAll || filtered, let associate {
            guard let rail = getTrackHeaders(runtime: runtime), let raw = children(rail),
                  raw.elementsEqual(headers, by: { CFEqual($0, $1) }),
                  raw.allSatisfy({ role($0) == kAXLayoutItemRole as String }) else { return "mixer_headers_incomplete" }
            let names = headers.compactMap { firstText($0, kAXDescriptionAttribute as String) }
            let labels = census.compactMap { firstText($0, kAXValueAttribute as String) }
            guard names.count == headers.count, labels.count == census.count else { return "mixer_strip_names_unread" }
            associate(names, labels, explicitAll)
            return nil
        }
        if requireUniqueMapping {
            // allTrackHeaders can filter out a child whose role failed to read. A matching
            // prefix alone cannot prove a mapping. Only known output strips may follow it.
            guard let rail = getTrackHeaders(runtime: runtime), let raw = children(rail),
                  raw.elementsEqual(headers, by: { CFEqual($0, $1) }),
                  raw.allSatisfy({ role($0) == kAXLayoutItemRole as String })
            else { return "mixer_headers_incomplete" }
            var tail = census.dropFirst(headers.count)
            if let last = tail.last, isMasterStrip(last, runtime: ax) { tail = tail.dropLast() }
            if selectionRows != nil {
                // Mixer-only returns precede Stereo Out. Only their fixed type
                // controls prove them, never the user-editable strip names.
                var returns = Set<String>()
                while let strip = tail.first, let type = typeNumberLabel(in: strip, runtime: ax),
                      StripTypeLabelObservation(label: type.label).observesAux {
                    guard returns.insert(type.label).inserted else { return "mixer_strips_differ_from_track_headers" }
                    tail = tail.dropFirst()
                }
            }
            if let output = tail.first {
                guard tail.count == 1, let name = firstText(output, kAXValueAttribute as String),
                      AXLocalePolicy.stereoOutputLabel.matches(name, mode: .exact)
                else { return "mixer_strips_differ_from_track_headers" }
            }
        }
        let scoped = requireUniqueMapping && selectionRows != nil
        var names = Set<String>()
        var uniqueRows: [String: Int] = [:]
        for (row, header) in headers.enumerated() {
            guard let headerName = firstText(header, kAXDescriptionAttribute as String),
                  let stripName = firstText(census[row], kAXValueAttribute as String) else {
                return "mixer_strip_names_unread"
            }
            guard headerName.utf8.elementsEqual(stripName.utf8) else { return "mixer_strips_differ_from_track_headers" }
            let unique = names.insert(headerName).inserted
            if legacy && headerName.isEmpty { return "mixer_names_not_unique" }
            guard unique || !folded else { return "mixer_view_folded_and_names_not_unique" }
            if scoped {
                if unique && !headerName.isEmpty { uniqueRows[headerName] = row }
                else { uniqueRows.removeValue(forKey: headerName) }
                continue
            }
            if requireUniqueMapping && (!unique || headerName.isEmpty) { return "mixer_names_not_unique" }
        }
        if scoped { selectionRows?(Dictionary(uniqueKeysWithValues: uniqueRows.values.map { ($0, headers[$0]) })) }
        return nil
    }

    /// Enumerate all track header rows.
    /// v3.1.8 (Issue #7) — Inspector contamination is prevented at the
    /// CONTAINER level by `getTrackHeaders` (only outlines/tables with
    /// AXLayoutItem children pass the fallback). Once a container is
    /// trusted (whether by identifier match or layout-item fallback),
    /// children are accepted as-is. This preserves backward compatibility
    /// with fake AX trees that don't set explicit roles on test rows.
    static func allTrackHeaders(runtime: Runtime = .production) -> [AXUIElement] {
        guard let headers = getTrackHeaders(runtime: runtime) else { return [] }
        let directChildren = AXHelpers.getChildren(headers, runtime: runtime.ax)
        guard !AXHelpers.walkStopped else { return [] }
        if !directChildren.isEmpty {
            for candidate in directChildren {
                guard !AXHelpers.walkStopped else { return [] }
                guard AXHelpers.getRole(candidate, runtime: runtime.ax) == kAXLayoutItemRole as String else { continue }
                // Re-read membership at the deciding filter before selection.
                var rows: [AXUIElement] = []
                for child in directChildren {
                    guard !AXHelpers.walkStopped else { return [] }
                    if AXHelpers.getRole(child, runtime: runtime.ax) == kAXLayoutItemRole as String { rows.append(child) }
                }
                return AXHelpers.walkStopped ? [] : rows
            }
            return AXHelpers.walkStopped ? [] : directChildren
        }

        let layoutItems = AXHelpers.findAllDescendants(of: headers, role: kAXLayoutItemRole, maxDepth: 3, runtime: runtime.ax)
        if !layoutItems.isEmpty {
            return layoutItems
        }
        return []
    }

    /// The state poller only needs the exact Arrange rail that Logic exposes near the window root.
    /// Search breadth-first so an earlier unrelated subtree is not recursively exhausted before a
    /// later shallow `AXList(identifier: "Track Headers")`. A positive exact match keeps the same
    /// row-status verdict as the full reader; absence is not decided here and must fall back to the
    /// depth-32 compatibility search below.
    static func shallowExactTrackHeadersRead(
        in window: AXUIElement,
        maximumDepth: Int = 8,
        runtime: Runtime = .production
    ) -> TrackHeaderRead? {
        guard !AXHelpers.walkStopped else { return .unreadable }
        let picker = projectPickerPreventsTrackRead(window, runtime: runtime)
        guard !AXHelpers.walkStopped else { return .unreadable }
        if picker { return .unavailable }
        var pending: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var next = 0
        while next < pending.count {
            guard !AXHelpers.walkStopped else { return .unreadable }
            let current = pending[next]
            next += 1
            let role = try? trackStringAttribute(
                current.element, kAXRoleAttribute as String, runtime: runtime.ax
            ).get()
            let exactLegacyList = role == (kAXListRole as String)
                && trackStringAttribute(
                    current.element, kAXIdentifierAttribute as String, runtime: runtime.ax
                ) == .success("Track Headers")
            let exactLiveGroup = role == (kAXGroupRole as String)
                && isTrackHeadersGroup(current.element, runtime: runtime.ax)
            if exactLegacyList || exactLiveGroup {
                return enumerateTrackHeaderRows(in: current.element, runtime: runtime.ax)
            }
            // A text field's descendants cannot own the Arrange rail. This also keeps an editor's
            // private accessibility tree outside the poller's read-only fast path.
            if role == (kAXTextFieldRole as String) || current.depth >= maximumDepth { continue }
            if let role, AXHelpers.contentTableRoles.contains(role) { continue }
            guard case .success(let children) = AXHelpers.childrenResult(current.element, runtime: runtime.ax)
            else { continue }
            pending.append(contentsOf: children.map { ($0, current.depth + 1) })
        }
        return nil
    }

    /// Status-preserving counterpart to `allTrackHeaders`, bound to a window
    /// already resolved by the caller. This is deliberately narrower than the
    /// historic best-effort API: a missing header container or any failed
    /// traversal is not an empty track list and must not be used to certify a
    /// destructive mutation.
    static func allTrackHeadersRead(
        in window: AXUIElement,
        runtime: Runtime = .production,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> TrackHeaderRead {
        allTrackHeadersReadWithRail(in: window, runtime: runtime, observingExposure: observingExposure).read
    }

    /// #1606: `allTrackHeadersRead` that also returns the rail it enumerated, so a caller can
    /// revalidate that rail on a later call instead of walking the window again.
    static func allTrackHeadersReadWithRail(
        in window: AXUIElement,
        runtime: Runtime = .production,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> (read: TrackHeaderRead, rail: AXUIElement?) {
        AXHelpers.deadlineSearch {
            guard !AXHelpers.walkStopped else { return (.unreadable, nil) }
            let picker = projectPickerPreventsTrackRead(window, runtime: runtime)
            guard !AXHelpers.walkStopped else { return (.unreadable, nil) }
            if picker { return (.unavailable, nil) }
            let candidates = trackHeaderCandidates(in: window, maxDepth: 32, runtime: runtime.ax,
                                                  observingExposure: observingExposure)
            return readTrackHeaderCandidatesWithRail(candidates, runtime: runtime.ax)
        }
    }

    /// A verdict-only counterpart to `allTrackHeadersRead`. A generic AX
    /// failure while finding the rail is not a missing rail; only -25205 and
    /// -25212 are structural absence. Keeping this variant separate preserves
    /// the legacy reader's best-effort contract for its existing callers.
    static func allTrackHeadersVerifiedRead(
        in window: AXUIElement,
        runtime: Runtime = .production,
        observingExposure: AXTrackBinding.Exposure? = nil,
        requiringUniqueRail: Bool = false,
        eventRows: EventListReadbackCollector.CensusRows? = nil,
        insideTables: Bool = false
    ) -> VerifiedTrackHeaderRead {
        guard !AXHelpers.walkStopped else { return .unreadable(stage: "track_header_search", status: "interrupted") }
        let picker = projectPickerPreventsTrackRead(window, runtime: runtime)
        guard !AXHelpers.walkStopped else { return .unreadable(stage: "track_header_search", status: "interrupted") }
        if picker { return .unavailable }
        switch verifiedTrackHeaderCandidates(in: window, maxDepth: 32, runtime: runtime.ax,
                                             observingExposure: observingExposure,
                                             eventRows: eventRows, insideTables: insideTables) {
        case .complete(let candidates):
            guard !AXHelpers.walkStopped else { return .unreadable(stage: "track_header_search", status: "interrupted") }
            if requiringUniqueRail,
               candidates.lists.count + candidates.scrollAreas.count + candidates.groups.count != 1 {
                return .unavailable
            }
            let read = readTrackHeaderCandidates(candidates, runtime: runtime.ax)
            guard !AXHelpers.walkStopped else { return .unreadable(stage: "track_header_rows", status: "interrupted") }
            switch read {
            case .read(let headers):
                return .read(headers)
            case .unavailable:
                return .unavailable
            case .unreadable:
                return .unreadable(stage: "track_header_rows", status: "unreadable")
            }
        case .unreadable(let stage, let status):
            return .unreadable(stage: stage, status: status)
        }
    }

    private static func readTrackHeaderCandidates(
        _ candidates: TrackHeaderCandidates,
        runtime: AXHelpers.Runtime
    ) -> TrackHeaderRead {
        readTrackHeaderCandidatesWithRail(candidates, runtime: runtime).read
    }

    private static func readTrackHeaderCandidatesWithRail(
        _ candidates: TrackHeaderCandidates,
        runtime: AXHelpers.Runtime
    ) -> (read: TrackHeaderRead, rail: AXUIElement?) {
        guard !AXHelpers.walkStopped else { return (.unreadable, nil) }
        for candidate in candidates.lists {
            return (enumerateTrackHeaderRows(in: candidate, runtime: runtime), candidate)
        }
        for candidate in candidates.scrollAreas {
            return (enumerateTrackHeaderRows(in: candidate, runtime: runtime), candidate)
        }
        for candidate in candidates.groups {
            return (enumerateTrackHeaderRows(in: candidate, runtime: runtime), candidate)
        }
        for candidate in candidates.outlinesAndTables {
            guard !AXHelpers.walkStopped else { return (.unreadable, nil) }
            switch AXHelpers.childrenResult(candidate, runtime: runtime) {
            case .failure:
                // This candidate was not established as the rail, so an
                // unrelated outline/table loading underneath the arrange window
                // cannot poison a readable named or group candidate elsewhere.
                continue
            case .success(let children):
                var hasLayoutItem = false
                var childRoleUnreadable = false
                for child in children {
                    guard !AXHelpers.walkStopped else { return (.unreadable, nil) }
                    switch trackStringAttribute(child, kAXRoleAttribute as String, runtime: runtime) {
                    case .success(let role):
                        hasLayoutItem = hasLayoutItem || role == (kAXLayoutItemRole as String)
                    case .failure:
                        childRoleUnreadable = true
                    }
                }
                // No positive Track Headers identity was found for this
                // outline/table. Its unreadable child therefore cannot make a
                // separately readable rail unavailable.
                guard !childRoleUnreadable else { continue }
                if hasLayoutItem {
                    return (enumerateTrackHeaderRows(in: candidate, runtime: runtime), candidate)
                }
            }
        }
        return (AXHelpers.walkStopped ? .unreadable : .unavailable, nil)
    }

    private struct TrackHeaderCandidates {
        var lists: [AXUIElement] = []
        var scrollAreas: [AXUIElement] = []
        var groups: [AXUIElement] = []
        var outlinesAndTables: [AXUIElement] = []
    }

    private enum TrackHeaderCandidatesRead {
        case complete(TrackHeaderCandidates)
        case unreadable(stage: String, status: String)
    }

    /// Historic candidate discovery for the shared best-effort read. A verified
    /// mutation uses `verifiedTrackHeaderCandidates` instead.
    private static func trackHeaderCandidates(
        in root: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil,
        groupDepth: Int? = nil
    ) -> TrackHeaderCandidates {
        let runtime = AXHelpers.searchEndsWithRequest ? runtime.stopping(when: { AXHelpers.walkStopped }) : runtime
        var candidates = TrackHeaderCandidates()

        func visit(_ element: AXUIElement, remainingDepth: Int) {
            // Measured on a fresh project (Logic 13.0, ~4 s after project.new, Logic near 100 % CPU):
            // each AX message waited on Logic and this ~590-node walk outlasted set_volume's 25 s
            // deadline (LB-48). Past the request's deadline the walk stops instead of holding the
            // AX actor for a response that has already been sent.
            if AXHelpers.walkStopped { return }
            // #1606: the only reader of this walk takes the FIRST "Track Headers" list in tree
            // order when there is one and ignores every other candidate, so the nodes after it
            // cannot change the answer. Stop there unless an exposure observer needs the whole tree.
            if observingExposure == nil, !candidates.lists.isEmpty { return }
            // #1606: one native message per visited node for role, identifier and children, as the
            // verified walk below does (r-291railbatch). This walk runs on every set_volume/set_pan
            // and its ~590-node walk was ~38 ms of an ~80 ms write on Logic 13.0, at separate reads per node. Each value keeps
            // its own status; nothing is cached between nodes or calls.
            let attributes = [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as [String]
            let metadata = runtime.attributeValuesResult == nil ? nil
                : AXHelpers.getNonHelpAttributes(element, attributes, runtime: runtime)
            func string(_ attribute: String) -> Result<String?, AXHelpers.AXStatusError> {
                guard let metadata, let index = attributes.firstIndex(of: attribute) else {
                    return trackStringAttribute(element, attribute, runtime: runtime)
                }
                switch metadata[index] {
                case .failure(let error) where trackStatusIsDefinitiveAbsence(error): return .success(nil)
                // #1606: a failed or mistyped batch value falls back to a fresh scalar read, as
                // before batching, so a batch fault cannot hide a higher-priority rail.
                case .success(.none): return .success(nil)
                case .success(let value as String): return .success(value)
                case .success, .failure: return trackStringAttribute(element, attribute, runtime: runtime)
                }
            }
            switch string(kAXRoleAttribute as String) {
            case .success(.some(let role)):
                observingExposure?.observeRole(element: element, role: role)
                if role == (kAXListRole as String),
                   case .success(let identifier) = string(kAXIdentifierAttribute as String),
                   identifier == "Track Headers" {
                    candidates.lists.append(element)
                } else if role == (kAXScrollAreaRole as String),
                          case .success(let identifier) = string(kAXIdentifierAttribute as String),
                          identifier == AXLocalePolicy.mixerPresentationTracks.canonical {
                    candidates.scrollAreas.append(element)
                } else if role == (kAXGroupRole as String),
                          maxDepth - remainingDepth <= (groupDepth ?? maxDepth),
                          // #1606: only the first rail group is ever read, so a later group needs
                          // no test unless an exposure observer wants every candidate.
                          candidates.groups.isEmpty || observingExposure != nil,
                          isTrackHeadersGroup(element, runtime: runtime) {
                    candidates.groups.append(element)
                } else if AXHelpers.contentTableRoles.contains(role) {
                    candidates.outlinesAndTables.append(element)
                    // The rail is never below a table's rows. With Logic's Browser open this walk read
                    // thousands of them and took 5 to 90 s. An exposure observer wants the whole tree.
                    if observingExposure == nil { return }
                }
            case .success(.none), .failure:
                observingExposure?.observeRole(element: element, role: nil)
                break
            }

            guard remainingDepth > 0 else { return }
            let childrenRead: Result<[AXUIElement], AXHelpers.AXStatusError>
            if let metadata, case .success(let value) = metadata[2],
               case .success(let projected) = AXHelpers.projectChildrenStatus(.success, value) {
                childrenRead = .success(projected)
            } else { childrenRead = AXHelpers.childrenResult(element, runtime: runtime) }
            guard case .success(let children) = childrenRead else {
                return
            }
            observingExposure?.observeChildren(element: element, children: children)
            for child in children {
                guard !AXHelpers.walkStopped else { return }
                visit(child, remainingDepth: remainingDepth - 1)
            }
        }

        visit(root, remainingDepth: maxDepth)
        return AXHelpers.walkStopped ? TrackHeaderCandidates() : candidates
    }

    /// Discover potential Track Headers rails while preserving failure status.
    /// A verified mutation asks whether its complete scope can be enumerated;
    /// consequently a role or child traversal that cannot be read is not the
    /// same observation as "no rail exists." The legacy best-effort APIs keep
    /// their flattening behavior, but this verdict path refuses on every status
    /// except AX's two definitive-absence answers (-25205/-25212). A positively
    /// read text input is not a rail container; its descendants are outside
    /// this discovery scope, not an unread competing Arrange rail.
    private static func verifiedTrackHeaderCandidates(
        in root: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil,
        eventRows: EventListReadbackCollector.CensusRows? = nil,
        insideTables: Bool = false
    ) -> TrackHeaderCandidatesRead {
        let runtime = AXHelpers.searchEndsWithRequest ? runtime.stopping(when: { AXHelpers.walkStopped }) : runtime
        var candidates = TrackHeaderCandidates()
        var encounteredUnreadableAX = false
        var unreadableStage = "track_header_candidate"
        var unreadableStatus = "unreadable"
        let structuralRoles = Set([
            kAXWindowRole, kAXGroupRole, kAXListRole, kAXScrollAreaRole,
            kAXLayoutItemRole, kAXOutlineRole, kAXTableRole, kAXTextFieldRole,
            kAXStaticTextRole, kAXButtonRole, kAXPopUpButtonRole, kAXSliderRole,
            kAXCheckBoxRole, kAXRadioButtonRole, kAXMenuRole, kAXMenuItemRole,
            kAXImageRole, kAXToolbarRole, kAXUnknownRole,
        ].map { $0 as String })

        func visit(_ element: AXUIElement, remainingDepth: Int, path: [Int], permitsCellFailure: Bool = false) {
            guard !encounteredUnreadableAX, !AXHelpers.walkStopped else { return }
            // One fresh native tuple for this visited node. Keep the full
            // discovery and every status; this is neither a cached rail nor
            // permission to reuse an earlier population observation.
            let attributes = [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as [String]
            let metadata = runtime.attributeValuesResult == nil ? nil
                : AXHelpers.getNonHelpAttributes(element, attributes, runtime: runtime)
            func string(_ attribute: String) -> Result<String?, AXHelpers.AXStatusError> {
                guard let metadata, let index = attributes.firstIndex(of: attribute) else {
                    return trackStringAttribute(element, attribute, runtime: runtime)
                }
                switch metadata[index] {
                case .failure(let error) where trackStatusIsDefinitiveAbsence(error): return .success(nil)
                case .failure(let error): return .failure(error)
                case .success(let value): return .success(value as? String)
                }
            }
            var knownMenuChildrenStage: String?
            var isRow = false
            var eventCell = false
            var diagnosticRole = "absent"
            switch string(kAXRoleAttribute as String) {
            case .success(.some(let role)):
                observingExposure?.observeRole(element: element, role: role)
                // Popup text controls can refuse AXChildren while the original
                // Arrange rail remains readable. They cannot contain an Arrange
                // rail; track/strip names are still independently read afterward.
                if role == (kAXTextFieldRole as String) { return }
                isRow = role == kAXRowRole as String
                eventCell = permitsCellFailure && role == kAXCellRole as String
                diagnosticRole = structuralRoles.contains(role) ? role : "unclassified"
                if role == (kAXMenuRole as String) {
                    knownMenuChildrenStage = "track_header_menu_children"
                } else if role == (kAXMenuItemRole as String) {
                    knownMenuChildrenStage = "track_header_menu_item_children"
                }
                if role == (kAXListRole as String),
                   case .success(let identifier) = string(kAXIdentifierAttribute as String),
                   identifier == "Track Headers" {
                    candidates.lists.append(element)
                } else if role == (kAXScrollAreaRole as String),
                          case .success(let identifier) = string(kAXIdentifierAttribute as String),
                          identifier == AXLocalePolicy.mixerPresentationTracks.canonical {
                    candidates.scrollAreas.append(element)
                } else if role == (kAXGroupRole as String),
                          isTrackHeadersGroup(element, runtime: runtime) {
                    candidates.groups.append(element)
                } else if AXHelpers.contentTableRoles.contains(role) {
                    candidates.outlinesAndTables.append(element)
                    // `insideTables`: the MIDI event reader wants every cell of its Event List read.
                    if observingExposure == nil, !insideTables { return }
                }
            case .success(.none):
                observingExposure?.observeRole(element: element, role: nil)
                break
            case .failure(let error):
                observingExposure?.observeRole(element: element, role: nil)
                encounteredUnreadableAX = true
                unreadableStage = "track_header_candidate_role"
                unreadableStatus = error.diagnosticLabel
                return
            }

            guard remainingDepth > 0 else { return }
            let children: Result<[AXUIElement], AXHelpers.AXStatusError>
            if let metadata {
                children = metadata[2].flatMap { AXHelpers.projectChildrenStatus(.success, $0) }
            } else { children = AXHelpers.childrenResult(element, runtime: runtime) }
            switch children {
            case .success(let children):
                observingExposure?.observeChildren(element: element, children: children)
                for (index, child) in children.enumerated() {
                    guard !encounteredUnreadableAX, !AXHelpers.walkStopped else { return }
                    let allowed = isRow && eventRows?.permitsFailure(
                        in: element, column: index, cellCount: children.count
                    ) == true
                    visit(child, remainingDepth: remainingDepth - 1, path: path + [index], permitsCellFailure: allowed)
                }
            // Virtual data cells and visible Lock/Mute cells can report failure.
            // Their contents cannot contain a track rail. The MIDI collector
            // still has to read the actual values on both passes.
            case .failure(let error) where eventCell && error.raw == AXError.failure.rawValue:
                return
            case .failure(let error) where error.isDefinitiveAbsence:
                return
            case .failure(let error):
                encounteredUnreadableAX = true
                unreadableStage = knownMenuChildrenStage ?? "track_header_candidate_children"
                unreadableStatus = error.diagnosticLabel
                Log.info("verified Track Headers child read refused: role=\(diagnosticRole), "
                         + "path=\(path.map(String.init).joined(separator: ".")), status=\(error.diagnosticLabel)",
                         subsystem: "ax")
                return
            }
        }

        visit(root, remainingDepth: maxDepth, path: [])
        if AXHelpers.walkStopped { return .unreadable(stage: "track_header_candidate", status: "interrupted") }
        return encounteredUnreadableAX
            ? .unreadable(stage: unreadableStage, status: unreadableStatus)
            : .complete(candidates)
    }

    private enum TrackDescendantsRead {
        case complete([AXUIElement])
        case unresolved
    }

    /// Unlike `findAllDescendants`, this walker retains AX failures. A failed
    /// child read cannot be flattened to `[]`, because that would create the
    /// exact false zero-count that a delete State-A witness must reject.
    private static func trackDescendantsRead(
        in element: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime
    ) -> TrackDescendantsRead {
        guard !AXHelpers.walkStopped else { return .unresolved }
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case .failure(let error):
            return trackStatusIsDefinitiveAbsence(error) ? .complete([]) : .unresolved
        case .success(let children):
            guard maxDepth > 0 else {
                return children.isEmpty ? .complete([]) : .unresolved
            }
            var descendants: [AXUIElement] = []
            for child in children {
                switch trackDescendantsRead(in: child, maxDepth: maxDepth - 1, runtime: runtime) {
                case .complete(let nested):
                    descendants.append(child)
                    descendants.append(contentsOf: nested)
                case .unresolved:
                    return .unresolved
                }
            }
            return .complete(descendants)
        }
    }

    /// Parse this rail using the same status-bearing row rules as discovery.
    /// Callers must independently retain its original window/path ownership;
    /// this parser does not discover a rail or grant custody of one.
    static func enumerateTrackHeaderRows(
        in headers: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> TrackHeaderRead {
        guard !AXHelpers.walkStopped else { return .unreadable }
        switch AXHelpers.childrenResult(headers, runtime: runtime) {
        case .failure:
            return .unreadable
        case .success(let directChildren):
            if !directChildren.isEmpty {
                var layoutItems: [AXUIElement] = []
                for child in directChildren {
                    guard !AXHelpers.walkStopped else { return .unreadable }
                    switch trackStringAttribute(child, kAXRoleAttribute as String, runtime: runtime) {
                    case .success(let role):
                        if role == (kAXLayoutItemRole as String) {
                            layoutItems.append(child)
                        }
                    case .failure:
                        return .unreadable
                    }
                }
                guard !AXHelpers.walkStopped else { return .unreadable }
                return .read(layoutItems.isEmpty ? directChildren : layoutItems)
            }

            switch trackDescendantsRead(in: headers, maxDepth: 3, runtime: runtime) {
            case .unresolved:
                return .unreadable
            case .complete(let descendants):
                var layoutItems: [AXUIElement] = []
                for child in descendants {
                    guard !AXHelpers.walkStopped else { return .unreadable }
                    switch trackStringAttribute(child, kAXRoleAttribute as String, runtime: runtime) {
                    case .success(let role):
                        if role == (kAXLayoutItemRole as String) {
                            layoutItems.append(child)
                        }
                    case .failure:
                        return .unreadable
                    }
                }
                guard !AXHelpers.walkStopped else { return .unreadable }
                return .read(layoutItems)
            }
        }
    }

    /// A missing metadata attribute is a structural answer while locating a
    /// rail; a genuine AX read failure is not. This keeps -25205/-25212 as the
    /// established absence classes without treating a transient traversal error
    /// as an empty track list.
    private static func trackStringAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        switch AXHelpers.getAttributeResult(element, attribute, runtime: runtime) as Result<String?, AXHelpers.AXStatusError> {
        case .failure(let error) where trackStatusIsDefinitiveAbsence(error):
            return .success(nil)
        case let result:
            return result
        }
    }

    private static func trackStatusIsDefinitiveAbsence(_ error: AXHelpers.AXStatusError) -> Bool {
        error.raw == AXError.attributeUnsupported.rawValue || error.raw == AXError.noValue.rawValue
    }

    // MARK: - Track Controls

    /// Find a track-header toggle control (Mute / Solo / Record-enable).
    ///
    /// #106: Logic Pro 12.x renders all three as `AXCheckBox` elements
    /// (live-confirmed on 12.2: `desc="Mute"/"Solo"/"Record Enable"`,
    /// `settable=false`, only `AXPress`) — NOT `AXButton`. The prior Mute/Solo
    /// locators searched only `kAXButtonRole` and therefore returned nil on
    /// 12.x, so `track.set_mute`/`set_solo` never reached an executable AX
    /// write and the whole channel chain fell through to `channels_exhausted`.
    /// Only the arm locator searched checkboxes (which is why arm at least
    /// found its element). This unifies all three on the checkbox-first match
    /// using the centralized `AXLocalePolicy` label sets, keeping the legacy
    /// `AXButton` description/title fallback for build drift.
    /// Every checkbox on a header the toggle locator would accept for `labels`, in tree order.
    ///
    /// Split out for the same reason `headerPanSliderCandidates` was: `--probe-selection-census`
    /// measures how many candidates survive the discriminator a site applies, and it has to call the
    /// SAME predicate the product runs. A copy drifts, and then the probe measures a rule the
    /// product no longer follows — which is the failure that census is itself a census of.
    ///
    /// This site was deliberately absent from that probe, with the reason recorded: the predicate
    /// closes over `labels`, so a survivor count taken with one label set says as much about the
    /// argument as about the tree, and "parameterised sites need their callers enumerated first".
    /// They are now enumerated — there are exactly three (`findTrackMuteButton`,
    /// `findTrackSoloButton`, `findTrackArmButton`) and each passes a fixed `AXLocalePolicy` set,
    /// so measuring all three measures the product's arguments rather than the probe author's.
    static func trackToggleCandidates(
        among checkboxes: [AXUIElement],
        labels: [String],
        runtime: AXHelpers.Runtime = .production
    ) -> [AXUIElement] {
        // Third atlas adoption. The predicate is unchanged in MEANING — `.prefix` in
        // `AXLocalePolicy.MatchMode` is exact-or-prefix, which is what the two clauses here spelled
        // out: exact preserves the historical arm locator semantics, prefix tolerates the trailing
        // state suffixes some Logic builds append to a checkbox description.
        //
        // Expressing it as a selector is what changes. `failClosed` means the caller can refuse an
        // ambiguous set instead of taking `.first`, and the rule now lives where the drift report
        // and the census can both read it.
        let selector = toggleSelector(labels: labels)
        return checkboxes.filter { checkbox in
            let candidate = AXResolvableCandidate.make(from: checkbox, runtime: runtime)
            return resolve(selector, in: [candidate], locale: "any") == .exact(index: 0)
        }
    }

    /// The atlas selector for a track-header toggle, built for a caller's label set.
    ///
    /// Parameterised because the site is: mute, solo and record-arm are the same locator with three
    /// fixed `AXLocalePolicy` sets, which is what let `--probe-selection-census` measure all three
    /// once their callers were enumerated.
    static func toggleSelector(labels: [String]) -> SemanticSelector {
        // The ID follows the label set, because `UIDriftReport` keys its affected-operations map on
        // it: filing all three under one ID would report a mute-locator drift as endangering solo
        // and record-arm, and vice versa. Derived from the policy sets rather than passed in, so a
        // caller cannot pair a label set with the wrong identity.
        let id: SelectorID
        if labels == UIFlow.solo.labels {
            id = .trackHeaderSoloToggle
        } else if labels == UIFlow.arm.labels {
            id = .trackHeaderArmToggle
        } else if labels == UIFlow.monitor.labels {
            id = .trackHeaderInputMonitoringToggle
        } else {
            id = .trackHeaderMuteToggle
        }
        return SemanticSelector(
            id: id,
            requiredRole: kAXCheckBoxRole as String,
            allowedSubroles: [],
            titleAliases: [:],
            ancestorConstraints: [],
            attributePredicates: [
                .attributes([kAXDescriptionAttribute as String], anyOf: labels, mode: .prefix),
            ],
            geometryHint: nil,
            minimumConfidence: 0.6,
            ambiguityPolicy: .failClosed
        )
    }

    static func findTrackToggleControl(
        in header: AXUIElement,
        labels: [String],
        legacyTitle: String,
        runtime: Runtime = .production
    ) -> AXUIElement? {
        findTrackToggleControl(in: header, labels: labels, legacyTitle: legacyTitle, ax: runtime.ax)
    }

    /// The same locator for a caller that already holds a header and only an AX runtime, which is
    /// what the poller's `AXValueExtractors.extractTrackState` has.
    static func findTrackToggleControl(
        in header: AXUIElement,
        labels: [String],
        legacyTitle: String,
        ax: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> AXUIElement? {
        let checkboxes = AXHelpers.findAllDescendants(
            of: header, role: kAXCheckBoxRole, maxDepth: 4, runtime: ax,
            observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) }
        )
        let candidates = trackToggleCandidates(among: checkboxes, labels: labels, runtime: ax)
        if let match = candidates.first {
            return match
        }
        // Legacy fallback: AXButton with description prefix / single-letter title.
        for label in labels {
            if let button = findButtonByDescriptionPrefix(in: header, prefix: label, runtime: ax, observingExposure: observingExposure) {
                return button
            }
        }
        return AXHelpers.findDescendant(of: header, role: kAXButtonRole, title: legacyTitle, runtime: ax,
            observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) })
    }

    /// One Arrange row as `tracks.arm_only` reads it right before its first write (#1704): the
    /// name and arm state, each nil when that read failed.
    struct LiveArmRow: Equatable, Sendable {
        let name: String?
        let isArmed: Bool?
    }

    /// Every Arrange row's name and arm state, read live through the status-preserving header
    /// reader. Nil when the rail itself could not be read completely: a row whose role failed to
    /// read is not dropped from the list, the whole read is refused.
    static func liveArmInventory(runtime: Runtime = .production) -> [LiveArmRow]? {
        guard let window = mainWindow(runtime: runtime),
              case .read(let headers) = allTrackHeadersVerifiedRead(in: window, runtime: runtime)
        else { return nil }
        var rows: [LiveArmRow] = []
        for header in headers {
            guard !AXHelpers.walkStopped else { return nil }
            var name: String?
            if case .success(.some(let read)) = AXValueExtractors.extractTrackNameResult(
                from: header, runtime: runtime.ax) {
                name = read
            }
            let armed = trackArmControl(in: header, ax: runtime.ax)
                .flatMap { AXValueExtractors.extractButtonState($0, runtime: runtime.ax) }
            rows.append(LiveArmRow(name: name, isArmed: armed))
        }
        return AXHelpers.walkStopped ? nil : rows
    }

    /// The record-enable control inside one track header.
    ///
    /// The arm write reads its result back here and the poller reads `isArmed` here, so the two
    /// cannot name different controls. They did until #1020: the poller matched the header by
    /// `trackRecordButton`, whose Spanish member `Grabar` is not inside `Activar grabación`, so
    /// `logic://tracks` read every Spanish track as disarmed while the write verified its arm.
    static func trackArmControl(
        in header: AXUIElement, ax: AXHelpers.Runtime, observingExposure: AXTrackBinding.Exposure? = nil
    ) -> AXUIElement? {
        findTrackToggleControl(
            in: header, labels: UIFlow.arm.labels, legacyTitle: "R", ax: ax,
            observingExposure: observingExposure
        )
    }

    /// Find the mute button on a track header.
    static func findTrackMuteButton(trackIndex: Int, runtime: Runtime = .production) -> AXUIElement? {
        guard let header = findTrackHeader(at: trackIndex, runtime: runtime) else { return nil }
        return findTrackToggleControl(
            in: header, labels: UIFlow.mute.labels, legacyTitle: AXLocalePolicy.legacyMuteTitle, runtime: runtime
        )
    }

    /// Find the solo button on a track header.
    static func findTrackSoloButton(trackIndex: Int, runtime: Runtime = .production) -> AXUIElement? {
        guard let header = findTrackHeader(at: trackIndex, runtime: runtime) else { return nil }
        return findTrackToggleControl(
            in: header, labels: UIFlow.solo.labels, legacyTitle: AXLocalePolicy.legacySoloTitle, runtime: runtime
        )
    }

    /// Find the record-arm button on a track header.
    /// Logic Pro 12 uses an `AXCheckBox` with description `녹음 활성화` (KR) or
    /// `Record Enable` (EN) inside each track header.
    static func findTrackArmButton(trackIndex: Int, runtime: Runtime = .production) -> AXUIElement? {
        guard let header = findTrackHeader(at: trackIndex, runtime: runtime) else { return nil }
        return trackArmControl(in: header, ax: runtime.ax)
    }

    /// What a header holds for Input Monitoring (#1693).
    enum InputMonitoringControl {
        case found(AXUIElement)
        /// The header's checkboxes were all read and none is Input Monitoring.
        case absent
        /// More than one checkbox matched; nothing is pressed.
        case ambiguous(Int)
        /// The header could not be read completely.
        case unreadable
    }

    /// The Input Monitoring checkbox inside one track header (#1693), for the target and every peer.
    ///
    /// Measured on Logic 13.0 (7801), ko-KR, 2026-12-08: every audio and software-instrument header
    /// carries an AXCheckBox described `입력 모니터링` with an EMPTY AXIdentifier, so the label set is
    /// the only handle there is. Checkbox role only (a same-label AXButton never shadows it), and the
    /// census must read the whole header and every checkbox description: an AX failure is
    /// `.unreadable`, never `.absent`. AXDescription only.
    static func inputMonitoringControl(in header: AXUIElement, ax: AXHelpers.Runtime) -> InputMonitoringControl {
        guard case .success(let census) = AXHelpers.censusDescendantResult(
            of: header, role: kAXCheckBoxRole as String, maxDepth: 4, runtime: ax, requiresCompleteTraversal: true
        ) else { return .unreadable }
        var candidates: [AXUIElement] = []
        for checkbox in census.matches {
            switch AXHelpers.getAttributeResult(checkbox, kAXDescriptionAttribute as String, runtime: ax)
                as Result<String?, AXHelpers.AXStatusError> {
            case .success(let description):
                if UIFlow.monitor.matches(description, mode: .exact) {
                    candidates.append(checkbox)
                }
            case .failure(let error) where error.isDefinitiveAbsence:
                continue
            case .failure:
                return .unreadable
            }
        }
        switch candidates.count {
        case 0: return .absent
        case 1: return .found(candidates[0])
        default: return .ambiguous(candidates.count)
        }
    }

    /// Find the track name text field on a header.
    static func findTrackNameField(trackIndex: Int, runtime: Runtime = .production) -> AXUIElement? {
        guard let header = findTrackHeader(at: trackIndex, runtime: runtime) else { return nil }
        return trackNameField(in: header, runtime: runtime)
    }

    /// The one text field on a track header, or nil when there is not exactly one.
    ///
    /// #628: the caller WRITES to whatever comes back — press, set `AXValue`, confirm. A blind
    /// first-match here does not merely read the wrong element, it renames it. So the text-field
    /// lookup counts, and more than one candidate returns nil rather than a guess.
    ///
    /// Returning nil is safe and is the reason this site was chosen first: the rename path falls
    /// through to select-then-menu and verifies either way, so refusing costs a slower route rather
    /// than the operation.
    ///
    /// Measured 2026-08-21 on Logic 12.3 via `--probe-locator-census AXTextField
    /// --probe-locator-from "Tracks header"`: **one** text field in the whole rail — only the
    /// selected track renders one — so per header the set is 0 or 1 and this changes no behaviour
    /// in the state it was measured in. It changes what happens in the state nobody has seen.
    ///
    /// The static-text fallback stays and is measured DEAD in that same state: `AXStaticText` from
    /// `Tracks header` counts **zero**. It is left rather than deleted because zero is a fact about
    /// one layout, not about every one, and a fallback that has never fired is cheaper to keep than
    /// a regression to rediscover. It is NOT reached on ambiguity — two text fields refuse outright,
    /// because falling to a static text there would write the name into a different element again.
    static func trackNameField(in header: AXUIElement, runtime: Runtime = .production) -> AXUIElement? {
        let census = AXHelpers.censusDescendant(
            of: header, role: kAXTextFieldRole, maxDepth: 4, runtime: runtime.ax)
        if census.candidates > 1 { return nil }
        if let only = census.element { return only }
        return AXHelpers.findDescendant(
            of: header, role: kAXStaticTextRole, maxDepth: 4, runtime: runtime.ax)
    }

}
