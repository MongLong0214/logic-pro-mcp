import ApplicationServices
import AppKit
// Carbon, only for the Text Input Source services: there is no modern replacement for reading
// which keyboard input source is active, and that reading is what explains a synthetic key
// arriving as a different character than it was posted as.
import Carbon
import Foundation

/// Track surface: enumerate/select tracks, mute/solo/arm/rename toggles, track creation via menu, and deletion.
extension AccessibilityChannel {
    // MARK: - Tracks

    // Only before a control write. A stopped verification cannot promise a safe retry.
    static func trackLookupInterrupted(_ operation: String) -> ChannelResult {
        let expired = AXHelpers.requestDeadlineReached
        return .error(HonestContract.encodeStateC(
            error: expired ? .operationTimeout : .cancelled,
            hint: expired ? "Time ran out before the track control could be located. Retry once Logic has settled."
                : "Track lookup was cancelled before a write.",
            extras: ["operation": operation, "write_attempted": false, "safe_to_retry": true]
        ))
    }

    struct RailDocument: @unchecked Sendable {
        let window: AXUIElement
        let path: String?
        let rawDocument: String?
        let name: String
        var unsavedChanges: Bool? = nil
        func owns(_ candidate: AXUIElement) -> Bool { CFEqual(window, candidate) }
        func sameWindow(as other: RailDocument) -> Bool { owns(other.window) }
    }

    // The typed poll can observe an empty rail too. Keep this evidence out of
    // Codable rows and out of independent project/file metadata reads.
    typealias RailRead = (states: [TrackState]?, yielded: Bool, document: RailDocument?, ambiguous: Bool)

    static func defaultGetTracks(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        let read = defaultGetTrackStates(runtime: runtime)
        guard !AXHelpers.requestDeadlineReached else { return trackLookupInterrupted("track.get_tracks") }
        guard let states = read else {
            return .error("Track population unavailable: the Arrange track rail could not be read.")
        }
        return encodeResult(states)
    }

    static func defaultGetTrackStates(runtime: AXLogicProElements.Runtime = .production) -> [TrackState]? {
        defaultGetTrackStates(runtime: runtime, stoppingWhen: { false }).states
    }

    /// #1079: the same walk, asking `stop` before each header and again inside it, right before
    /// the header's AXHelp reads (`extractTrackState(stoppingBeforeHelp:)`). Once it answers true
    /// the walk ends there: `yielded` is true and no states are returned, since a partial list
    /// would read as a project with fewer tracks. Help reads already under way run to their end.
    static func defaultGetTrackStates(
        runtime: AXLogicProElements.Runtime = .production,
        preferringShallowExactRail: Bool = false,
        observingDocument: Bool = false,
        stoppingWhen stop: () -> Bool
    ) -> RailRead {
        // Keep acquisition failure distinct from a successfully observed empty rail.
        // The shared reader tolerates unrelated loading subtrees, but rejects an
        // unreadable rail or row role rather than shifting the remaining row indices.
        let window: AXUIElement
        let openingDocument: String?
        if observingDocument {
            switch AXLogicProElements.pollWindow(runtime: runtime) {
            case .found(let front): window = front
            case .ambiguous: return (nil, false, nil, true)
            case .unavailable: return (nil, false, nil, false)
            }
            guard case .success(let value) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime)
            else { return (nil, false, nil, false) }
            openingDocument = value
        } else {
            guard case .found(let front) = AXLogicProElements.arrangeWindowRead(runtime: runtime)
            else { return (nil, false, nil, false) }
            window = front
            openingDocument = nil
        }
        let headerRead = preferringShallowExactRail
            ? AXHelpers.deadlineSearch { AXLogicProElements.shallowExactTrackHeadersRead(in: window, runtime: runtime) }
                ?? AXLogicProElements.allTrackHeadersRead(in: window, runtime: runtime)
            : AXLogicProElements.allTrackHeadersRead(in: window, runtime: runtime)
        guard case .read(let headers) = headerRead else { return (nil, false, nil, false) }
        return readTrackStates(from: headers, in: window, runtime: runtime,
                               observingDocument: observingDocument, openingDocument: openingDocument, stoppingWhen: stop)
    }

    /// Read the retained rail, rather than rediscovering a possibly different window.
    static func readTrackStates(
        from headers: [AXUIElement], in window: AXUIElement? = nil,
        runtime: AXLogicProElements.Runtime, exposure: AXTrackBinding.Exposure? = nil,
        readingTypeHelp: Bool = true, observingDocument: Bool = false, openingDocument: String? = nil, stoppingWhen stop: () -> Bool
    ) -> RailRead {
        let document: String?
        if observingDocument { document = openingDocument }
        else if let window, case .success(let observed?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) {
            document = observed
        } else { document = nil }
        var states: [TrackState] = []
        states.reserveCapacity(headers.count)
        for (index, header) in headers.enumerated() {
            if stop() { return (nil, true, nil, false) }
            func extract() -> TrackState? {
                AXValueExtractors.extractTrackState(
                    from: header, index: index, runtime: runtime.ax,
                    observingStackChildren: { exposure?.observeDisclosureChildren(header: header, children: $0, selected: $1) },
                    observingExposure: exposure,
                    readingTypeHelp: readingTypeHelp,
                    stoppingBeforeHelp: stop)
            }
            // Population reads already omit focus-moving type Help. Scalar
            // selectors also query Help, so omit it for this entire header
            // extraction. Keep non-Help scalar evidence and the ordinary reader.
            let extracted = readingTypeHelp ? extract() : AXHelpers.HelpReadGuard.$current.withValue(
                AXHelpers.HelpReadGuard(allowHelpReads: false, stop: { false }), operation: extract)
            guard var state = extracted else { return (nil, true, nil, false) }
            // The poll replaces an inspection's rows in the cache. It has to read
            // the same Hide checkbox, or its unread value counts as an edit.
            if !readingTypeHelp || observingDocument, let window {
                state.hideButtonReadback = readTrackHideButton(header, in: window, runtime: runtime, exposure: exposure)
            }
            exposure?.observeStackState(header: header, isStackHeader: state.isStackHeader, collapsed: state.stackCollapsed)
            if let window, let document, state.liveIdentityBacked, state.placeholder != true {
                // Baseline rows were already exposed and keep ordinary custody. Only
                // newly acquired headers depend on this temporary disclosure's lifetime.
                let scope = exposure.flatMap { value in
                    value.originalHeaders.contains(where: { CFEqual($0, header) }) ? nil : value
                }
                // Original rows return to the owned navigation's original
                // population. Newly exposed rows instead retain its lifetime.
                let population: [AXUIElement]
                if scope == nil, let exposure, !exposure.originalHeaders.isEmpty {
                    population = exposure.originalHeaders
                } else { population = headers }
                let binding = AXTrackBinding.Binding(window: window, header: header, document: document, runtime: runtime,
                    exposure: scope, observedStackHeader: state.isStackHeader, observedHeaders: population)
                if binding.projectPath != nil { state.physicalBinding = binding }
            }
            states.append(state)
        }
        guard observingDocument, let window,
              case .found(let front) = AXLogicProElements.pollWindow(runtime: runtime),
              CFEqual(front, window),
              case .success(let end) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime)
        else { return (states, false, nil, false) }
        guard end == document else { return (nil, false, nil, true) }
        let title: String = AXHelpers.getAttribute(window, kAXTitleAttribute, runtime: runtime.ax) ?? ""
        let name = projectName(fromWindowTitle: title).trimmingCharacters(in: .whitespacesAndNewlines)
        var path: String? = nil
        if let document {
            guard let local = AXMixerStripBinding.projectPath(ofDocument: document),
                  (local as NSString).pathExtension.lowercased() == "logicx"
            else { return (nil, false, nil, true) }
            if !ProjectCommandEnvironment().isProvisional(local, runtime.logicProPID()) { path = local }
        } else if !isCreatedProjectWindowTitle(title) {
            return (states, false, nil, false)
        }
        let label = name.isEmpty ? path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } : name
        guard let label else { return (states, false, nil, false) }
        let rail = RailDocument(window: window, path: path, rawDocument: document, name: label,
            unsavedChanges: unsavedChanges(in: window, runtime: runtime))
        return (states, false, rail, false)
    }

    /// Read the one direct physical Hide checkbox, never an aggregate/name/ordinal join.
    /// Missing, ambiguous, foreign or unreadable controls stay unknown; no Help or actuation.
    static func readTrackHideButton(_ header: AXUIElement, in window: AXUIElement,
                                    runtime: AXLogicProElements.Runtime, exposure: AXTrackBinding.Exposure? = nil) -> Bool? {
        let ax = runtime.ax
        guard case .success(let children) = AXHelpers.childrenResult(header, runtime: ax) else { return nil }
        exposure?.observeChildren(element: header, children: children)
        var matches: [AXUIElement] = []
        for child in children {
            guard case .success(.some(let role)) = AXHelpers.getAttributeResult(
                child, kAXRoleAttribute as String, runtime: ax) as Result<String?, AXHelpers.AXStatusError> else { return nil }
            exposure?.observeRole(element: child, role: role)
            guard role == kAXCheckBoxRole as String else { continue }
            guard case .success(.some(let label)) = AXHelpers.getAttributeResult(
                child, kAXDescriptionAttribute as String, runtime: ax) as Result<String?, AXHelpers.AXStatusError> else { return nil }
            if AXLocalePolicy.trackHideControl.matches(label) { matches.append(child) }
        }
        guard matches.count == 1, let control = matches.first,
              let parent: AXUIElement = AXHelpers.getAttribute(control, kAXParentAttribute as String, runtime: ax),
              CFEqual(parent, header),
              let owner: AXUIElement = AXHelpers.getAttribute(control, kAXWindowAttribute as String, runtime: ax),
              CFEqual(owner, window),
              case .success(.some(let value)) = AXHelpers.getAttributeResult(
                control, kAXValueAttribute as String, runtime: ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
              value == 0 || value == 1, exposure?.isCurrent ?? true else { return nil }
        return value == 1
    }

    /// One request's observed disclosure. No selection, viewport or musical
    /// writes recover custody. Only its still-owned original workspace focus
    /// may be restored after all acquired disclosures have been reversed.
    // One mutation-gate-owned request mutates this navigation. The request-local
    // reader below only corroborates retained AX facts; it never actuates UI.
    final class OwnedTrackStackObservationNavigation: @unchecked Sendable {
        @TaskLocal private static var interruptedInverse = false
        static var restoringInterruptedAcquisition: Bool { interruptedInverse }

        /// Cancel the reading, not its already-owned inverse. The child inherits
        /// the original trace, live gate and deadline, but can await click landing
        /// despite caller cancellation. All physical custody checks still apply.
        /// No population read or publication is inside this private scope.
        func restoreAfterInterruptedRead(stoppingWhen stop: @escaping @Sendable () -> Bool) async -> SessionPopulationObservation.UIEffects {
            await Self.duringInterruptedInverse {
                await self.restore(stoppingWhen: stop)
            }
        }

        /// Run only an already-owned cleanup after the caller's read was
        /// interrupted. Cancellation is ignored inside the scope; the original
        /// gate, deadline and every native custody check remain mandatory.
        static func duringInterruptedInverse<T: Sendable>(
            _ operation: @escaping @Sendable () async -> T
        ) async -> T {
            await Task {
                await Self.$interruptedInverse.withValue(true) {
                    await operation()
                }
            }.value
        }

        final class ReadFocusScope: @unchecked Sendable {
            private let lock = NSLock()
            private var navigation: OwnedTrackStackObservationNavigation?
            private var passiveMixer: PassiveMixerReadFocus?
            private var passiveHeader: PassiveHeaderReadFocus?
            private var passiveRoutingHeader: (PassiveRoutingReadFocus, AXLogicProElements.Runtime)?
            private var association: HeldSelectionAssociation?
            private var routingPopupFocus: (@Sendable () -> Bool)?
            private var mixerInverseFocus: PassiveMixerReadFocus?
            func retain(_ navigation: OwnedTrackStackObservationNavigation?) {
                lock.withLock { self.navigation = navigation; passiveMixer = nil; passiveHeader = nil; passiveRoutingHeader = nil; association = nil; routingPopupFocus = nil; mixerInverseFocus = nil }
            }
            func retainRoutingPopupFocus(_ proof: (@Sendable () -> Bool)?) {
                lock.withLock { routingPopupFocus = proof }
            }
            func retainMixerInverseFocus(_ proof: PassiveMixerReadFocus?) {
                lock.withLock { mixerInverseFocus = proof }
            }
            func retainOriginalMixerReadFocus(_ proof: PassiveMixerReadFocus) {
                // The owned selection excursion may retire association custody.
                // Keep its independently captured original read witness, without
                // reacquiring association actions or replacing header witnesses.
                lock.withLock { passiveMixer = proof }
            }
            func retainAssociation(_ observation: HeldSelectionAssociation) {
                lock.withLock { association = observation }
            }
            func retainPassiveMixer(in window: AXUIElement, logic: AXLogicProElements.Runtime, includingHeader: Bool = true) {
                let candidate = PassiveMixerReadFocus(window: window, logic: logic)
                let header = includingHeader ? PassiveHeaderReadFocus(window: window, logic: logic) : nil
                lock.withLock { passiveMixer = candidate; passiveHeader = header; passiveRoutingHeader = nil }
            }
            func retainPassiveRouting(in window: AXUIElement, logic: AXLogicProElements.Runtime, includingHeader: Bool) {
                let candidate = PassiveMixerReadFocus(window: window, logic: logic)
                let header: PassiveRoutingReadFocus?
                if includingHeader, case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic) {
                    header = PassiveRoutingReadFocus(window: window, document: document, runtime: logic)
                } else { header = nil }
                lock.withLock { passiveMixer = candidate; passiveHeader = nil; passiveRoutingHeader = header.map { ($0, logic) } }
            }
            // Chooses read ordering only. The association's complete current
            // proof is still renewed before each Help read; mixed navigation
            // and restoration witnesses keep their existing observation order.
            var hasOnlyAssociationReadFocus: Bool {
                lock.withLock {
                    association != nil && navigation == nil && passiveMixer == nil && passiveHeader == nil
                        && passiveRoutingHeader == nil && routingPopupFocus == nil && mixerInverseFocus == nil
                }
            }
            func permits() -> Bool {
                let held = lock.withLock { (navigation, passiveMixer, association, passiveHeader, routingPopupFocus, passiveRoutingHeader, mixerInverseFocus) }
                // An owned popup or selection inverse deliberately holds temporary
                // focus. Corroborate it before touching irreversible original witnesses.
                return held.4?() == true || held.6?.permits() == true
                    || held.0?.permitsHeldPassiveHeaderFocus() == true || held.1?.permits() == true
                    || held.2?.permitsPassiveFocusRead() == true || held.3?.permits() == true
                    || held.5.map { $0.0.permits(runtime: $0.1) } == true
            }

            /// An original immutable numeric name label is not a rename editor.
            /// Corroborates Help-free read custody, including an already-owned
            /// disclosure's exposed-header association. The label supplies no
            /// keyboard, selection or musical-write authority by itself.
            final class PassiveHeaderReadFocus: @unchecked Sendable {
                let logic: AXLogicProElements.Runtime
                let pid: pid_t
                let app: AXUIElement
                let window: AXUIElement
                let title: String
                let document: String
                let focus: AXUIElement
                let header: AXUIElement
                let rail: AXUIElement
                let path: [AXUIElement]
                private var lost = false

                init?(window: AXUIElement, logic: AXLogicProElements.Runtime) {
                    guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                          let pid = logic.logicProPID(), let app = AXLogicProElements.appRoot(runtime: logic),
                          let title = AXHelpers.getTitle(window, runtime: logic.ax),
                          case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                          let url = URL(string: document), url.isFileURL,
                          url.host == nil || url.host == "" || url.host == "localhost",
                          let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                          let header: AXUIElement = AXHelpers.getAttribute(focus, kAXParentAttribute as String, runtime: logic.ax),
                          let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: logic),
                          case .read(let rows) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: logic),
                          rows.filter({ CFEqual($0, header) }).count == 1 else { return nil }
                    var path = [rail]
                    while !CFEqual(path.last!, window) {
                        guard path.count < 12,
                              let parent: AXUIElement = AXHelpers.getAttribute(path.last!, kAXParentAttribute as String, runtime: logic.ax),
                              !path.contains(where: { CFEqual($0, parent) }) else { return nil }
                        path.append(parent)
                    }
                    self.logic = logic; self.pid = pid; self.app = app; self.window = window
                    self.title = title; self.document = document; self.focus = focus
                    self.header = header; self.rail = rail; self.path = path
                    guard permits() else { return nil }
                }

                private func absent(_ attribute: String) -> Bool {
                    switch AXHelpers.getAttributeResult(focus, attribute, runtime: logic.ax)
                        as Result<AnyObject?, AXHelpers.AXStatusError> {
                    case .success(nil): return true
                    case .failure(let error) where error.isDefinitiveAbsence: return true
                    default: return false
                    }
                }

                func permits() -> Bool {
                    corroborates(focusedOn: focus)
                }

                /// Only an independently current passive Mixer source can
                /// bracket the inverse of our own focus excursion. The retained
                /// label's metadata and reciprocal CF ancestry stay unchanged.
                func permitsOwnedMixerInverseMetadata(from source: PassiveMixerReadFocus) -> Bool {
                    guard source.pid == pid, CFEqual(source.app, app), CFEqual(source.window, window),
                          source.document.utf8.elementsEqual(document.utf8), source.permits() else { return false }
                    return corroborates(focusedOn: source.focus)
                }

                private func corroborates(focusedOn expectedFocus: AXUIElement) -> Bool {
                    var permitted = false
                    defer { if !permitted { lost = true } }
                    guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                          logic.logicProPID() == pid, logic.focusedApplicationPID() == pid,
                          AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: logic.ax) as Bool? == true,
                          let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                          let focusedWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax),
                          CFEqual(main, window), CFEqual(focusedWindow, window),
                          AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
                          case .success(.some(let doc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                          doc.utf8.elementsEqual(document.utf8),
                          let currentFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                          CFEqual(currentFocus, expectedFocus),
                          AXHelpers.getRole(focus, runtime: logic.ax) == kAXTextFieldRole as String,
                          AXHelpers.isAttributeSettable(focus, kAXValueAttribute as String, runtime: logic.ax) == false,
                          case .success(.some(let raw)) = AXHelpers.getAttributeResult(focus, kAXValueAttribute as String,
                              runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                          CFGetTypeID(raw) == CFNumberGetTypeID(), let number = raw as? NSNumber, number.doubleValue == 0,
                          absent(kAXInsertionPointLineNumberAttribute as String), absent(kAXSelectedTextRangeAttribute as String),
                          absent(kAXSelectedTextAttribute as String),
                          let owner: AXUIElement = AXHelpers.getAttribute(focus, kAXWindowAttribute as String, runtime: logic.ax),
                          CFEqual(owner, window),
                          // Initial binding discovers the unique original rail across the
                          // whole window. This read-only focus witness then revalidates
                          // that held rail, not unrelated plug-in/Inspector subtrees.
                          // Fresh original window/title/document and physical ancestry
                          // above and below still prevent chooser or foreign custody.
                          case .read(let rows) = AXLogicProElements.allTrackHeadersVerifiedRead(in: rail, runtime: logic),
                          rows.filter({ CFEqual($0, header) }).count == 1,
                          case .success(let children) = AXHelpers.childrenResult(header, runtime: logic.ax),
                          children.filter({ CFEqual($0, focus) }).count == 1 else { return false }
                    let roles = children.map { AXHelpers.getRole($0, runtime: logic.ax) }
                    guard roles.allSatisfy({ $0 != nil }), roles.filter({ $0 == kAXTextFieldRole as String }).count == 1 else { return false }
                    for (child, parent) in zip([focus, header] + path.dropLast(), [header] + path) {
                        guard case .success(let siblings) = AXHelpers.childrenResult(parent, runtime: logic.ax),
                              siblings.filter({ CFEqual($0, child) }).count == 1,
                              let actualParent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute as String, runtime: logic.ax),
                              CFEqual(actualParent, parent) else { return false }
                    }
                    guard let finalFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                          CFEqual(finalFocus, expectedFocus),
                          case .success(.some(let finalDoc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                          finalDoc.utf8.elementsEqual(document.utf8),
                          (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                    permitted = true
                    return true
                }
            }

            /// A passive strip exposes a zero insertion sentinel on Logic 12.3.
            /// This witness grants only its caller's bounded semantic read:
            /// no-navigation track acquisition or explicitly permitted routing acquisition.
            /// The caller's Help guard remains decisive; this proof grants neither
            /// keyboard/selection actions nor musical write permission.
            // Copied AX identities and already-Sendable callbacks have no shared mutable Swift storage.
            // Every read still requires the existing current owner, focus and custody predicates.
            struct PassiveMixerReadFocus: @unchecked Sendable {
                private let acquisitionPermitted: @Sendable () -> Bool
                let logic: AXLogicProElements.Runtime
                let pid: pid_t
                let app: AXUIElement
                let window: AXUIElement
                let title: String
                let document: String
                let focus: AXUIElement
                let binding: AXLogicProElements.MixerAreaBinding

                init?(window: AXUIElement, logic: AXLogicProElements.Runtime,
                      acquisitionPermitted: @escaping @Sendable () -> Bool = {
                          (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                      }) {
                    guard acquisitionPermitted(),
                          let pid = logic.logicProPID(),
                          let app = AXLogicProElements.appRoot(runtime: logic),
                          let title = AXHelpers.getTitle(window, runtime: logic.ax),
                          case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                          let url = URL(string: document), url.isFileURL,
                          url.host == nil || url.host == "" || url.host == "localhost",
                          let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                          let mixer: AXUIElement = AXHelpers.getAttribute(focus, kAXParentAttribute as String, runtime: logic.ax),
                          AXHelpers.getRole(mixer, runtime: logic.ax) == kAXLayoutAreaRole as String,
                          AXLocalePolicy.mixerNamedElement.containsNormalized(AXHelpers.getDescription(mixer, runtime: logic.ax)),
                          let outer: AXUIElement = AXHelpers.getAttribute(mixer, kAXParentAttribute as String, runtime: logic.ax),
                          AXHelpers.getRole(outer, runtime: logic.ax) == kAXGroupRole as String,
                          AXLocalePolicy.mixerNamedElement.containsNormalized(AXHelpers.getDescription(outer, runtime: logic.ax))
                    else { return nil }
                    // Do not rediscover Mixer via its Help-reading candidate census:
                    // no-navigation inspection must not query any focus-moving Help.
                    var reversePath = [mixer]
                    while !CFEqual(reversePath.last!, window) {
                        guard reversePath.count < 12,
                              let parent: AXUIElement = AXHelpers.getAttribute(reversePath.last!, kAXParentAttribute as String, runtime: logic.ax),
                              !reversePath.contains(where: { CFEqual($0, parent) }) else { return nil }
                        reversePath.append(parent)
                    }
                    let binding = AXLogicProElements.MixerAreaBinding(mixer: mixer, owners: [], path: reversePath.reversed())
                    self.acquisitionPermitted = acquisitionPermitted
                    self.logic = logic; self.pid = pid; self.app = app; self.window = window
                    self.title = title; self.document = document; self.focus = focus; self.binding = binding
                    guard permits() else { return nil }
                }

                private func zeroNumber(_ attribute: String) -> Bool {
                    guard case .success(.some(let value)) = AXHelpers.getAttributeResult(focus, attribute,
                        runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                        CFGetTypeID(value) == CFNumberGetTypeID(), let number = value as? NSNumber else { return false }
                    return number.doubleValue == 0
                }

                private func noValue(_ attribute: String) -> Bool {
                    guard case .failure(let error) = AXHelpers.getAttributeResult(focus, attribute,
                        runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError> else { return false }
                    return error == .init(raw: AXError.noValue.rawValue)
                }

                func permits() -> Bool { permits(nativeInputPopup: nil, nativeInputSource: nil) }

                func permits(nativeInputPopup: AccessibilityChannel.NativeOutputReadPopup?,
                             nativeInputSource: AXMixerInputSlotBinding?) -> Bool {
                    func focusedWindowMatches() -> Bool {
                        let reading: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                            app, kAXFocusedWindowAttribute as String, runtime: logic.ax)
                        if case .success(.some(let value)) = reading, CFGetTypeID(value) == AXUIElementGetTypeID() {
                            return CFEqual(unsafeBitCast(value, to: AXUIElement.self), window)
                        }
                        guard case .failure(let error) = reading, error.raw == AXError.noValue.rawValue,
                              (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                              let popup = nativeInputPopup, let source = nativeInputSource,
                              CFEqual(source.owner.window, window), CFEqual(source.owner.mixer, binding.mixer),
                              source.owner.document.utf8.elementsEqual(document.utf8),
                              let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: binding.mixer, runtime: logic.ax),
                              strips.strips.filter({ CFEqual($0, source.owner.strip) }).count == 1,
                              let children = AXLogicProElements.childrenIfRead(source.owner.strip, runtime: logic.ax),
                              children.filter({ CFEqual($0, source.control) }).count == 1,
                              let parent: AXUIElement = AXHelpers.getAttribute(source.control, kAXParentAttribute as String, runtime: logic.ax),
                              CFEqual(parent, source.owner.strip),
                              AXHelpers.getRole(source.control, runtime: logic.ax) == kAXButtonRole as String,
                              AXHelpers.getDescription(source.control, runtime: logic.ax)?.utf8.elementsEqual(source.source.utf8) == true,
                              AccessibilityChannel.checkedOutputPopupMenus(in: binding.mixer, runtime: logic.ax)?.isEmpty == true,
                              AccessibilityChannel.currentInputMenuAssignment(in: popup.root, runtime: logic.ax) != nil,
                              let current = AccessibilityChannel.NativeOutputReadPopup.read(
                                physical: source.owner, app: app, pid: pid, runtime: logic), current.matches(popup) else { return false }
                        return true
                    }
                    guard acquisitionPermitted(),
                          logic.logicProPID() == pid, logic.focusedApplicationPID() == pid,
                          let currentApp = AXLogicProElements.appRoot(runtime: logic), CFEqual(app, currentApp),
                          AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: logic.ax) as Bool? == true,
                          let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                          CFEqual(main, window), focusedWindowMatches(),
                          AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
                          case .success(.some(let doc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                          doc.utf8.elementsEqual(document.utf8),
                          let currentFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                          CFEqual(currentFocus, focus),
                          AXHelpers.getRole(focus, runtime: logic.ax) == kAXLayoutItemRole as String,
                          AXHelpers.isAttributeSettable(focus, kAXValueAttribute as String, runtime: logic.ax) == false,
                          noValue(kAXValueAttribute as String), noValue(kAXSelectedTextAttribute as String),
                          zeroNumber(kAXNumberOfCharactersAttribute as String), zeroNumber(kAXInsertionPointLineNumberAttribute as String),
                          AXHelpers.getRole(binding.mixer, runtime: logic.ax) == kAXLayoutAreaRole as String,
                          AXLocalePolicy.mixerNamedElement.containsNormalized(AXHelpers.getDescription(binding.mixer, runtime: logic.ax)),
                          let first = binding.path.first, CFEqual(first, window),
                          let last = binding.path.last, CFEqual(last, binding.mixer) else { return false }
                    for (parent, child) in zip(binding.path, binding.path.dropFirst()) {
                        guard case .success(let children) = AXHelpers.childrenResult(parent, runtime: logic.ax),
                              children.filter({ CFEqual($0, child) }).count == 1,
                              let observedParent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute as String, runtime: logic.ax),
                              CFEqual(parent, observedParent) else { return false }
                    }
                    guard let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: binding.mixer, runtime: logic.ax),
                          strips.strips.filter({ CFEqual($0, focus) }).count == 1,
                          let parent: AXUIElement = AXHelpers.getAttribute(focus, kAXParentAttribute as String, runtime: logic.ax),
                          CFEqual(parent, binding.mixer),
                          let finalFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                          CFEqual(finalFocus, focus),
                          case .success(.some(let finalDoc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                          finalDoc.utf8.elementsEqual(document.utf8) else { return false }
                    return true
                }
            }
        }
        let logic: AXLogicProElements.Runtime
        let mouse: AXMouseHelper.Runtime
        let pid: pid_t
        let app: AXUIElement
        let window: AXUIElement
        let title: String
        let document: String
        let rail: AXUIElement
        let header: AXUIElement
        let disclosure: AXUIElement
        private let hiddenControl: AXUIElement?
        private let hiddenMenuPath: [AXUIElement]?
        private let originalSelectionPresentation: [[Data]]?
        let originalHeaders: [AXUIElement]
        let originalFocus: AXUIElement
        private let originalWorkspacePath: [AXUIElement]?
        let selected: [AXUIElement]
        let transport: AXLogicProElements.ObservedTransportActivity
        let referenceIsCurrent: @Sendable () async -> Bool
        private struct Viewport { let control: AXUIElement; let value: Double }
        private typealias Disclosure = (header: AXUIElement, disclosure: AXUIElement)
        private struct AcquiredDisclosure {
            let target: Disclosure
            let beforeHeaders: [AXUIElement]
            let afterHeaders: [AXUIElement]
            var revealedStacksWereClosed = false
        }
        private let viewport: [Viewport]
        private var observedFocus: AXUIElement
        private var expandedHeaders: [AXUIElement]?
        private var releaseUnverified = false
        private struct PassiveFocusControl {
            let element: AXUIElement
            let role: String
            let sliderValue: Double?
        }
        private var completedClickFocus: (target: Disclosure, controls: [PassiveFocusControl])?
        private var acceptedPassiveClickFocus: (target: Disclosure, controls: [PassiveFocusControl])?
        private var originalPassiveFocus: (target: Disclosure, controls: [PassiveFocusControl])?
        private var restorationStarted = false
        private var acquired: [AcquiredDisclosure] = []
        private var pending: [Disclosure]
        private(set) var exposure: AXTrackBinding.Exposure?
        private(set) var effects = SessionPopulationObservation.UIEffects()

        var hasPendingHiddenTrackViewExposure: Bool {
            hiddenControl != nil && !restorationStarted && !effects.navigationPerformed
        }

        init?(window: AXUIElement, logic: AXLogicProElements.Runtime, mouse: AXMouseHelper.Runtime,
              expectedProject: TargetDescriptor?, requiresProjectReference: Bool,
              referenceIsCurrent: @escaping @Sendable () async -> Bool) {
            // The system-wide focused-application AX read needs this process's
            // window-server connection first; an unread/foreign PID still refuses.
            _ = logic.onScreenWindowList()
            guard let pid = logic.logicProPID() else {
                Log.info("Population navigation acquisition unavailable: process identity", subsystem: "ax"); return nil
            }
            guard let app = AXLogicProElements.appRoot(runtime: logic),
                  let title = AXHelpers.getTitle(window, runtime: logic.ax),
                  case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  let url = URL(string: document), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost" else {
                Log.info("Population navigation acquisition unavailable: project identity", subsystem: "ax"); return nil
            }
            guard let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: logic),
                  case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: logic) else {
                Log.info("Population navigation acquisition unavailable: header rail", subsystem: "ax"); return nil
            }
            guard
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  let selected = Self.selectedHeaders(headers, ax: logic.ax) else {
                Log.info("Population navigation acquisition unavailable: focus or selection", subsystem: "ax"); return nil
            }
            guard let viewport = Self.readViewport(window, ax: logic.ax) else {
                Log.info("Population navigation acquisition unavailable: viewport", subsystem: "ax"); return nil
            }
            guard let transport = try? AXLogicProElements.observedTransportActivity(in: window, runtime: logic,
                    checking: { try SessionPopulationObservation.requireOwnedAcquisition() }),
                  !transport.isPlaying, !transport.isRecording else {
                Log.info("Population navigation acquisition unavailable: stopped transport", subsystem: "ax"); return nil
            }
            if requiresProjectReference {
                guard expectedProject?.projectName?.utf8.elementsEqual(AccessibilityChannel.projectName(fromWindowTitle: title).utf8) == true,
                      expectedProject?.projectFilePath?.utf8.elementsEqual(url.path.utf8) == true else { return nil }
            }
            guard let disclosureRead = Self.disclosureStates(in: headers, runtime: logic) else { return nil }
            let hiddenView = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: logic)
            let hiddenControl = hiddenView?.shown == false ? hiddenView?.control : nil
            let hiddenMenuPath = hiddenControl == nil ? nil : Self.hiddenMenuPath(in: app, runtime: logic)
            let focusedPID = logic.focusedApplicationPID()
            guard hiddenMenuPath != nil || focusedPID == pid else {
                Log.info("Population navigation acquisition unavailable: foreground process identity", subsystem: "ax"); return nil
            }
            let targets = (hiddenControl.flatMap { control in headers.first.map { [($0, control)] } } ?? []) + disclosureRead.collapsed
            guard let first = targets.first else {
                Log.info("Population navigation acquisition unavailable: no held exposure control", subsystem: "ax"); return nil
            }
            self.logic = logic; self.mouse = mouse; self.pid = pid; self.app = app
            self.window = window; self.title = title; self.document = document; self.rail = rail
            header = first.0; disclosure = first.1; originalHeaders = headers
            self.hiddenControl = hiddenControl
            self.hiddenMenuPath = hiddenMenuPath
            pending = targets
            originalFocus = focus; observedFocus = focus; self.selected = selected
            originalSelectionPresentation = hiddenMenuPath == nil ? nil
                : Self.selectionPresentation(selected, headers: headers, ax: logic.ax)
            originalWorkspacePath = Self.workspacePath(focus, in: window, ax: logic.ax, permitsContainer: hiddenControl != nil)
            if hiddenControl != nil {
                guard originalWorkspacePath != nil,
                      AXHelpers.isAttributeSettable(focus, kAXFocusedAttribute as String, runtime: logic.ax) == true else {
                    Log.info("Population navigation acquisition unavailable: original focus restoration", subsystem: "ax"); return nil
                }
            }
            self.transport = transport; self.viewport = viewport; self.referenceIsCurrent = referenceIsCurrent
            // A saved/current collapsed header may already own keyboard focus on
            // its immutable numeric name field. Hold that exact child; never
            // admit arbitrary text focus or acquire an editing value as passive.
            if hiddenControl == nil, selected.count == 1, CFEqual(selected[0], first.0) {
                let controls = passiveFocusControls(first)
                if controls.filter({ $0.sliderValue == nil && CFEqual($0.element, focus) }).count == 1 {
                    originalPassiveFocus = (first, controls)
                }
            }
        }

        /// The bound AX leaf does not dispatch an input event to the system's
        /// keyboard owner. Hold and reread its entire physical menu path; this
        /// cannot authorize the global mouse route used by stack disclosures.
        private static func hiddenMenuPath(in app: AXUIElement, runtime: AXLogicProElements.Runtime) -> [AXUIElement]? {
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  case .success(.some(let bar)) = AXHelpers.getAttributeResult(app, kAXMenuBarAttribute as String,
                    runtime: runtime.ax) as Result<AXUIElement?, AXHelpers.AXStatusError>,
                  AXHelpers.getRole(bar, runtime: runtime.ax) == kAXMenuBarRole as String,
                  case .success(let bars) = AXHelpers.childrenResult(bar, runtime: runtime.ax) else { return nil }
            func unique(_ children: [AXUIElement], role: String, labels: AXLocalePolicy.LabelSet?) -> AXUIElement? {
                var matches: [AXUIElement] = []
                for child in children {
                    guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                          case .success(.some(let actualRole)) = AXHelpers.getAttributeResult(child, kAXRoleAttribute as String,
                            runtime: runtime.ax) as Result<String?, AXHelpers.AXStatusError> else { return nil }
                    guard actualRole == role else { continue }
                    if let labels {
                        guard case .success(let title) = AXHelpers.getAttributeResult(child, kAXTitleAttribute as String,
                            runtime: runtime.ax) as Result<String?, AXHelpers.AXStatusError> else { return nil }
                        guard labels.matches(title) else { continue }
                    }
                    matches.append(child)
                }
                return matches.count == 1 ? matches[0] : nil
            }
            guard let track = unique(bars, role: kAXMenuBarItemRole as String, labels: AXLocalePolicy.trackMenuBar),
                  case .success(let tracks) = AXHelpers.childrenResult(track, runtime: runtime.ax),
                  let menu = unique(tracks, role: kAXMenuRole as String, labels: nil),
                  case .success(let leaves) = AXHelpers.childrenResult(menu, runtime: runtime.ax),
                  let leaf = unique(leaves, role: kAXMenuItemRole as String, labels: AXLocalePolicy.toggleHideViewMenuItem),
                  case .success(.some(true)) = AXHelpers.getAttributeResult(leaf, kAXEnabledAttribute as String,
                    runtime: runtime.ax) as Result<Bool?, AXHelpers.AXStatusError>,
                  case .success(let actions) = AXHelpers.getActionNamesResult(leaf, runtime: runtime.ax),
                  actions.contains(kAXPressAction as String) else { return nil }
            return [bar, track, menu, leaf]
        }

        private func isBoundHiddenMenuTarget(_ target: Disclosure) -> Bool {
            guard let hiddenControl, let held = hiddenMenuPath, CFEqual(target.disclosure, hiddenControl),
                  let current = Self.hiddenMenuPath(in: app, runtime: logic) else { return false }
            return same(held, current)
        }

        /// Track's menu is application-global. Its final reread cannot by itself
        /// bind AXPress to the document whose view was acquired. Finish stop
        /// callbacks before the final scope sample; they can themselves read AX
        /// focus and must not leave an already sampled document authorizing Press.
        private func hiddenMenuActionBoundary(stoppingWhen stop: @Sendable () -> Bool) -> Bool {
            guard !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  logic.logicProPID() == pid,
                  let currentApp = AXLogicProElements.appRoot(runtime: logic), CFEqual(app, currentApp),
                  !stop(), logic.logicProPID() == pid,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(focus, observedFocus),
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax),
                  CFEqual(main, window), CFEqual(focusedWindow, window),
                  AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
                  case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  currentDocument.utf8.elementsEqual(document.utf8) else { return false }
            return true
        }

        private static func workspacePath(_ focus: AXUIElement, in window: AXUIElement,
                                          ax: AXHelpers.Runtime, permitsContainer: Bool = false) -> [AXUIElement]? {
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let role = AXHelpers.getRole(focus, runtime: ax),
                  role == "AXLayoutArea" || role == kAXGroupRole as String
                    || (permitsContainer && role == kAXListRole as String),
                  let owner: AXUIElement = AXHelpers.getAttribute(focus, kAXWindowAttribute as String, runtime: ax),
                  CFEqual(owner, window) else { return nil }
            var path = [focus]
            for _ in 0..<32 {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      let child = path.last else { return nil }
                if CFEqual(child, window) { return path }
                guard let parent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute as String, runtime: ax),
                      !path.contains(where: { CFEqual($0, parent) }),
                      case .success(let children) = AXHelpers.childrenResult(parent, runtime: ax),
                      children.filter({ CFEqual($0, child) }).count == 1 else { return nil }
                path.append(parent)
            }
            return nil
        }

        /// Reuse the same status-preserving direct-child shape at every revealed rail.
        /// An open revealed stack can also reveal grandchildren. Retain the actually
        /// deciding closed states separately from the historical exposure delta.
        private static func disclosureStates(in headers: [AXUIElement], runtime logic: AXLogicProElements.Runtime)
            -> (collapsed: [Disclosure], allStacksClosed: Bool)? {
            var collapsed: [Disclosure] = []
            var allStacksClosed = true
            for header in headers {
                guard case .success(let children) = AXHelpers.childrenResult(header, runtime: logic.ax) else { return nil }
                var triangles: [AXUIElement] = []
                for child in children {
                    guard case .success(.some(let role)) = AXHelpers.getAttributeResult(
                        child, kAXRoleAttribute as String, runtime: logic.ax) as Result<String?, AXHelpers.AXStatusError> else { return nil }
                    if role == kAXDisclosureTriangleRole as String { triangles.append(child) }
                }
                guard triangles.count <= 1 else { return nil }
                if let triangle = triangles.first {
                    guard case .success(.some(let value)) = AXHelpers.getAttributeResult(
                        triangle, kAXValueAttribute as String, runtime: logic.ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
                          value == 0 || value == 1 else { return nil }
                    if value != 0 || CFGetTypeID(value) != CFNumberGetTypeID() { allStacksClosed = false }
                    if value == 0 {
                        // Two rows cannot authorize two gestures on one physical control.
                        guard !collapsed.contains(where: {
                            CFEqual($0.header, header) || CFEqual($0.disclosure, triangle)
                        }) else { return nil }
                        collapsed.append((header, triangle))
                    }
                }
            }
            return (collapsed, allStacksClosed)
        }

        private static func selectedHeaders(_ headers: [AXUIElement], ax: AXHelpers.Runtime) -> [AXUIElement]? {
            var selected: [AXUIElement] = []
            for header in headers {
                let reading = AXHelpers.getAttributeResult(header, kAXSelectedAttribute as String,
                    runtime: ax) as Result<Bool?, AXHelpers.AXStatusError>
                guard case .success(.some(let value)) = reading else {
                    return nil
                }
                if value { selected.append(header) }
            }
            return selected
        }

        /// A byte-exact, unique presentation envelope, never a TrackBinding or
        /// semantic identity. It can permit only the already-held Hide View inverse.
        private static func selectionPresentation(_ selected: [AXUIElement], headers: [AXUIElement],
                                                  ax: AXHelpers.Runtime) -> [[Data]]? {
            var names: [Data] = []
            for header in headers {
                guard case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(from: header, runtime: ax),
                      !name.isEmpty else { return nil }
                names.append(Data(name.utf8))
            }
            var result: [[Data]] = []
            for header in selected {
                guard let index = headers.firstIndex(where: { CFEqual($0, header) }),
                      names.filter({ $0 == names[index] }).count == 1,
                      case .success(.some(let role)) = AXHelpers.getAttributeResult(header, kAXRoleAttribute as String,
                        runtime: ax) as Result<String?, AXHelpers.AXStatusError>,
                      case .success(.some(let description)) = AXHelpers.getAttributeResult(header, kAXDescriptionAttribute as String,
                        runtime: ax) as Result<String?, AXHelpers.AXStatusError>, !description.isEmpty else { return nil }
                result.append([Data(role.utf8), names[index], Data(description.utf8)])
            }
            return result
        }

        private func selectedTracksRemainVisible(_ selected: [AXUIElement]) -> Bool {
            for header in selected {
                guard case .success(let children) = AXHelpers.childrenResult(header, runtime: logic.ax) else { return false }
                var matches: [AXUIElement] = []
                for child in children {
                    guard case .success(.some(let role)) = AXHelpers.getAttributeResult(child, kAXRoleAttribute as String,
                        runtime: logic.ax) as Result<String?, AXHelpers.AXStatusError> else { return false }
                    guard role == kAXCheckBoxRole as String else { continue }
                    guard case .success(let description) = AXHelpers.getAttributeResult(child, kAXDescriptionAttribute as String,
                        runtime: logic.ax) as Result<String?, AXHelpers.AXStatusError> else { return false }
                    if AXLocalePolicy.trackHideControl.matches(description) { matches.append(child) }
                }
                guard matches.count == 1, let control = matches.first,
                      let owner: AXUIElement = AXHelpers.getAttribute(control, kAXWindowAttribute as String, runtime: logic.ax),
                      CFEqual(owner, window),
                      case .success(.some(let flag)) = AXHelpers.getAttributeResult(control, kAXValueAttribute as String,
                        runtime: logic.ax) as Result<NSNumber?, AXHelpers.AXStatusError>, flag.doubleValue == 0 else { return false }
            }
            return true
        }

        private static func readViewport(_ rail: AXUIElement, ax: AXHelpers.Runtime,
                                         exposure: AXTrackBinding.Exposure? = nil) -> [Viewport]? {
            guard case .success(let census) = AXLogicProElements.viewportScrollBarCensus(of: rail, runtime: ax,
                observingRole: { exposure?.observeRole(element: $0, role: $1) },
                observingChildren: { exposure?.observeChildren(element: $0, children: $1) }) else { return nil }
            var values: [Viewport] = []
            for control in census.matches {
                guard case .success(.some(let value)) = AXHelpers.getAttributeResult(
                    control, kAXValueAttribute as String, runtime: ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
                      value.doubleValue.isFinite else { return nil }
                values.append(.init(control: control, value: value.doubleValue))
            }
            return values
        }

        private func same(_ a: [AXUIElement], _ b: [AXUIElement]) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy { CFEqual($0, $1) }
        }

        private func value(_ target: Disclosure) -> Int? {
            let observed: Int?
            if hiddenControl.map({ CFEqual($0, target.disclosure) }) == true {
                if case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: logic),
                   let view = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: logic),
                   CFEqual(view.control, target.disclosure) { observed = view.shown ? 1 : 0 }
                else { observed = nil }
            } else {
                observed = AXLogicProElements.heldTrackDisclosureValue(header: target.header, disclosure: target.disclosure, runtime: logic)
            }
            if !restorationStarted, acquired.contains(where: {
                CFEqual($0.target.header, target.header) && CFEqual($0.target.disclosure, target.disclosure)
            }) {
                exposure?.observeValue(header: target.header, disclosure: target.disclosure, value: observed)
            }
            return observed
        }

        private var forwardExposure: AXTrackBinding.Exposure? {
            restorationStarted || acquired.isEmpty ? nil : exposure
        }

        private func acquiredHeadersRemainOwned(_ headers: [AXUIElement]) -> Bool {
            guard let forwardExposure else { return true }
            forwardExposure.observeHeaders(headers)
            return !forwardExposure.hasObservedLoss
        }

        private func owned(target: Disclosure, expectedHeaders: [AXUIElement]?, expectedValue: Int?,
                           hiddenViewCleanup: Bool = false, stoppingWhen stop: @Sendable () -> Bool) async -> Bool {
            guard !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  await referenceIsCurrent(), logic.logicProPID() == pid,
                  isBoundHiddenMenuTarget(target) || logic.focusedApplicationPID() == pid,
                  let currentApp = AXLogicProElements.appRoot(runtime: logic), CFEqual(app, currentApp),
                  case .success(.elements(let windows)) = AXHelpers.getAXUIElementArrayRead(app, kAXWindowsAttribute as String, runtime: logic.ax),
                  windows.filter({ CFEqual($0, window) }).count == 1,
                  isBoundHiddenMenuTarget(target) || AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: logic.ax) as Bool? == true,
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax),
                  CFEqual(main, window), CFEqual(focusedWindow, window),
                  restorationStarted || acquired.isEmpty || exposure?.isCurrent == true,
                  AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
                  case .success(.some(let doc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  doc.utf8.elementsEqual(document.utf8), !AXLogicProElements.dialogPresent(runtime: logic),
                  AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: logic,
                    observingExposure: forwardExposure).map({ CFEqual($0, rail) }) == true,
                  case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: logic,
                    observingExposure: forwardExposure),
                  acquiredHeadersRemainOwned(headers),
                  headers.filter({ CFEqual($0, target.header) }).count == 1,
                  acquired.allSatisfy({ entry in
                      headers.filter({ CFEqual($0, entry.target.header) }).count == 1
                          && (CFEqual(entry.target.disclosure, target.disclosure) || value(entry.target) == 1)
                  }),
                  same(headers.filter { row in originalHeaders.contains { CFEqual($0, row) } }, originalHeaders),
                  expectedHeaders.map({ same(headers, $0) }) ?? true else {
                Log.info("Population navigation ownership unavailable: process, project or held rail membership", subsystem: "ax"); return false
            }
            let sampledSelection = Self.selectedHeaders(headers, ax: logic.ax)
            guard let currentSelection = sampledSelection else { return false }
            if hiddenViewCleanup {
                guard restorationStarted, acquired.isEmpty, isBoundHiddenMenuTarget(target),
                      let originalSelectionPresentation,
                      Self.selectionPresentation(currentSelection, headers: headers, ax: logic.ax) == originalSelectionPresentation,
                      expectedValue == 0 ? same(currentSelection, selected) : selectedTracksRemainVisible(currentSelection) else { return false }
            } else if !same(currentSelection, selected) {
                Log.info("Population navigation ownership unavailable: selection", subsystem: "ax"); return false
            }
            guard let currentValue = value(target), expectedValue.map({ $0 == currentValue }) ?? true else {
                Log.info("Population navigation ownership unavailable: held control value", subsystem: "ax"); return false
            }
            let sampledViewport = Self.readViewport(window, ax: logic.ax, exposure: forwardExposure)
            guard let currentViewport = sampledViewport, currentViewport.count == viewport.count,
                  zip(currentViewport, viewport).allSatisfy({ CFEqual($0.control, $1.control) && $0.value == $1.value }) else {
                Log.info("Population navigation ownership unavailable: viewport", subsystem: "ax"); return false
            }
            guard let currentTransport = try? AXLogicProElements.observedTransportActivity(in: window, runtime: logic,
                    observingExposure: forwardExposure,
                    checking: { try SessionPopulationObservation.requireOwnedAcquisition() }),
                  CFEqual(currentTransport.controlBar, transport.controlBar), CFEqual(currentTransport.play, transport.play),
                  CFEqual(currentTransport.record, transport.record), !currentTransport.isPlaying, !currentTransport.isRecording else {
                Log.info("Population navigation ownership unavailable: transport", subsystem: "ax"); return false
            }
            guard let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  retainCompletedPassiveFocus(focus), !stop(), logic.logicProPID() == pid,
                  isBoundHiddenMenuTarget(target) || logic.focusedApplicationPID() == pid,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let finalFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(finalFocus, focus),
                  let finalMain: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                  let finalWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax),
                  CFEqual(finalMain, window), CFEqual(finalWindow, window),
                  case .success(.some(let finalDoc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  finalDoc.utf8.elementsEqual(document.utf8) else {
                Log.info("Population navigation ownership unavailable: final focus or process", subsystem: "ax"); return false
            }
            return true
        }

        private func retainCompletedPassiveFocus(_ focus: AXUIElement) -> Bool {
            if CFEqual(focus, observedFocus) { return true }
            // Native ownership reads can move focus between the exact controls
            // held before our completed click. Revalidate that same passive
            // custody, not a new role/name/index match or arbitrary workspace.
            guard completedClickFocus != nil, let accepted = passiveClickFocus(matching: focus),
                  permitsHeldPassiveHeaderFocus(),
                  let current: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(current, focus) else { return false }
            // Preserve this independently validated tuple before another click
            // replaces completedClickFocus with its own target's controls.
            acceptedPassiveClickFocus = accepted
            observedFocus = focus
            if !effects.changed.contains("keyboard_focus") { effects.changed.append("keyboard_focus") }
            return true
        }

        private func frame(_ target: Disclosure) -> CGRect? {
            guard case .success(let position) = AXHelpers.getAttributeResult(target.disclosure, kAXPositionAttribute as String, runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                  case .success(let size) = AXHelpers.getAttributeResult(target.disclosure, kAXSizeAttribute as String, runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                  let point = AXHelpers.point(fromRawAttribute: position), let extent = AXHelpers.size(fromRawAttribute: size),
                  point.x.isFinite, point.y.isFinite, extent.width.isFinite, extent.height.isFinite,
                  extent.width > 0, extent.height > 0 else { return nil }
            return CGRect(origin: point, size: extent)
        }

        private func noEditingAttribute(_ field: AXUIElement, _ attribute: String) -> Bool {
            let reading = AXHelpers.getAttributeResult(field, attribute, runtime: logic.ax)
                as Result<AnyObject?, AXHelpers.AXStatusError>
            switch reading {
            case .success(nil): return true
            case .failure(let error) where error.isDefinitiveAbsence: return true
            default: return false
            }
        }

        private func isPassiveFocusControl(_ field: AXUIElement, expectedRole: String,
                                           sliderValue: Double? = nil) -> Bool {
            // A completed disclosure click can focus an already-held header
            // slider. This permits reads and the original workspace inverse,
            // never a slider action or value write. Editing metadata or a changed
            // numeric value ends the exception; names/ordinals grant no custody.
            if expectedRole == kAXSliderRole as String {
                guard let sliderValue, sliderValue.isFinite,
                      AXHelpers.getRole(field, runtime: logic.ax) == expectedRole,
                      AXHelpers.isAttributeSettable(field, kAXValueAttribute as String, runtime: logic.ax) == true,
                      case .success(.some(let raw)) = AXHelpers.getAttributeResult(field, kAXValueAttribute as String,
                        runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                      CFGetTypeID(raw) == CFNumberGetTypeID(), let value = raw as? NSNumber,
                      value.doubleValue == sliderValue,
                      let owner: AXUIElement = AXHelpers.getAttribute(field, kAXWindowAttribute as String, runtime: logic.ax),
                      CFEqual(owner, window) else { return false }
                for attribute in [kAXInsertionPointLineNumberAttribute, kAXSelectedTextRangeAttribute,
                                  kAXSelectedTextAttribute, kAXNumberOfCharactersAttribute] {
                    guard case .failure(let error) = AXHelpers.getAttributeResult(field, attribute as String,
                        runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                          error.isDefinitiveAbsence else { return false }
                }
                // Metadata reads are AX boundaries too. Do not let their old
                // numeric sample authorize an inverse after a concurrent change.
                guard case .success(.some(let finalRaw)) = AXHelpers.getAttributeResult(field, kAXValueAttribute as String,
                    runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                      CFGetTypeID(finalRaw) == CFNumberGetTypeID(), let finalValue = finalRaw as? NSNumber,
                      finalValue.doubleValue == sliderValue else { return false }
                return true
            }
            guard let role = AXHelpers.getRole(field, runtime: logic.ax),
                  role == expectedRole,
                  role == kAXTextFieldRole as String || role == kAXRadioButtonRole as String,
                  AXHelpers.isAttributeSettable(field, kAXValueAttribute as String, runtime: logic.ax) == false,
                  case .success(.some(let value)) = AXHelpers.getAttributeResult(
                    field, kAXValueAttribute as String, runtime: logic.ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
                  value.doubleValue == (role == kAXRadioButtonRole as String ? 1 : 0),
                  noEditingAttribute(field, kAXInsertionPointLineNumberAttribute as String),
                  noEditingAttribute(field, kAXSelectedTextRangeAttribute as String),
                  let owner: AXUIElement = AXHelpers.getAttribute(field, kAXWindowAttribute as String, runtime: logic.ax),
                  CFEqual(owner, window) else { return false }
            return true
        }

        private func passiveFocusControls(_ target: Disclosure) -> [PassiveFocusControl] {
            guard case .success(let children) = AXHelpers.childrenResult(target.header, runtime: logic.ax) else { return [] }
            var controls: [PassiveFocusControl] = []
            var roles = Set<String>()
            for child in children {
                guard let role = AXHelpers.getRole(child, runtime: logic.ax) else { return [] }
                if role == kAXSliderRole as String {
                    guard case .success(.some(let raw)) = AXHelpers.getAttributeResult(child, kAXValueAttribute as String,
                        runtime: logic.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                          CFGetTypeID(raw) == CFNumberGetTypeID(), let value = raw as? NSNumber else { continue }
                    if isPassiveFocusControl(child, expectedRole: role, sliderValue: value.doubleValue) {
                        controls.append(.init(element: child, role: role, sliderValue: value.doubleValue))
                    }
                    continue
                }
                if role == kAXTextFieldRole as String || role == kAXRadioButtonRole as String {
                    guard roles.insert(role).inserted else { return [] }
                    if isPassiveFocusControl(child, expectedRole: role) { controls.append(.init(element: child, role: role, sliderValue: nil)) }
                }
            }
            return controls
        }

        /// A completed click can focus its pre-held passive name or selected radio.
        /// Their role/value and unique child identity remain required; this read
        /// exception grants no radio action, selection setter or keyboard command.
        func permitsHeldPassiveHeaderFocus() -> Bool {
            let usingOriginal = !effects.navigationPerformed && originalPassiveFocus != nil
            var permitted = false
            defer {
                // A sampled loss cannot renew the initial read exception on a retry.
                if usingOriginal && !permitted { originalPassiveFocus = nil }
            }
            guard !releaseUnverified,
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  let completed = passiveClickFocus(matching: focus),
                  let held = completed.controls.first(where: { CFEqual($0.element, focus) }),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  logic.logicProPID() == pid, logic.focusedApplicationPID() == pid,
                  let currentApp = AXLogicProElements.appRoot(runtime: logic), CFEqual(currentApp, app),
                  AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: logic.ax) as Bool? == true,
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax),
                  CFEqual(main, window), CFEqual(focusedWindow, window),
                  case .success(.some(let doc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  doc.utf8.elementsEqual(document.utf8),
                  case .success(let rows) = AXHelpers.childrenResult(rail, runtime: logic.ax),
                  !usingOriginal || same(rows, originalHeaders),
                  rows.filter({ CFEqual($0, completed.target.header) }).count == 1,
                  same(rows.filter { row in originalHeaders.contains { CFEqual($0, row) } }, originalHeaders),
                  let currentSelection = Self.selectedHeaders(rows, ax: logic.ax), same(currentSelection, selected),
                  completed.controls.filter({ CFEqual($0.element, focus) }).count == 1,
                  AXHelpers.getRole(focus, runtime: logic.ax) == held.role,
                  isPassiveFocusControl(focus, expectedRole: held.role, sliderValue: held.sliderValue),
                  case .success(let children) = AXHelpers.childrenResult(completed.target.header, runtime: logic.ax),
                  children.filter({ CFEqual($0, focus) }).count == 1,
                  passiveFocusControls(completed.target).contains(where: {
                    CFEqual($0.element, focus) && $0.role == held.role && $0.sliderValue == held.sliderValue
                  }),
                  AXLogicProElements.heldTrackDisclosureValue(header: completed.target.header,
                    disclosure: completed.target.disclosure, runtime: logic).map({ !usingOriginal || $0 == 0 }) == true,
                  let finalFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(finalFocus, focus) else { return false }
            permitted = true
            return true
        }

        private func passiveClickFocus(matching focus: AXUIElement) -> (target: Disclosure, controls: [PassiveFocusControl])? {
            if !effects.navigationPerformed, !restorationStarted, acquired.isEmpty,
               let original = originalPassiveFocus, CFEqual(focus, originalFocus),
               original.controls.filter({ CFEqual($0.element, focus) }).count == 1 { return original }
            if let completed = completedClickFocus,
               completed.controls.filter({ CFEqual($0.element, focus) }).count == 1 { return completed }
            // A nested owned click can leave focus on the outer control. Retain
            // only the exact already accepted focus, not arbitrary past labels.
            guard let accepted = acceptedPassiveClickFocus, CFEqual(focus, observedFocus),
                  accepted.controls.filter({ CFEqual($0.element, focus) }).count == 1 else { return nil }
            return accepted
        }

        private func click(target: Disclosure, expectedHeaders: [AXUIElement]?, expectedValue: Int?, stoppingWhen stop: @Sendable () -> Bool) async -> Bool {
            if let held = hiddenMenuPath, hiddenControl.map({ CFEqual($0, target.disclosure) }) == true {
                guard await owned(target: target, expectedHeaders: expectedHeaders, expectedValue: expectedValue, stoppingWhen: stop),
                      isBoundHiddenMenuTarget(target), let leaf = held.last,
                      !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      hiddenMenuActionBoundary(stoppingWhen: stop) else { return false }
                effects.navigationPerformed = true; effects.restoration = "not_restored"
                if !effects.attempted.contains("hidden_track_view") { effects.attempted.append("hidden_track_view") }
                // ACK is not the outcome. The caller still requires independent
                // held-control value, membership, focus and custody readback.
                _ = AXHelpers.performAction(leaf, kAXPressAction as String, runtime: logic.ax)
                completedClickFocus = (target, [])
                return true
            }
            guard await owned(target: target, expectedHeaders: expectedHeaders, expectedValue: expectedValue, stoppingWhen: stop),
                  let frame = frame(target),
                  let pair = mouse.prepareMouseClick(CGPoint(x: frame.midX, y: frame.midY), 1) else { return false }
            let controls = passiveFocusControls(target)
            guard
                  let hitTest = logic.ax.elementAtPosition,
                  case .success(.some(let hit)) = hitTest(app, CGPoint(x: frame.midX, y: frame.midY)), CFEqual(hit, target.disclosure),
                  await owned(target: target, expectedHeaders: expectedHeaders, expectedValue: expectedValue, stoppingWhen: stop),
                  !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  !stop(), logic.logicProPID() == pid, logic.focusedApplicationPID() == pid,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  self.frame(target) == frame,
                  case .success(.some(let finalHit)) = hitTest(app, CGPoint(x: frame.midX, y: frame.midY)), CFEqual(finalHit, target.disclosure),
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax), CFEqual(focus, observedFocus),
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax), CFEqual(main, window),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax), CFEqual(focusedWindow, window),
                  AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
                  case .success(.some(let doc)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  doc.utf8.elementsEqual(document.utf8) else { return false }
            // Deciding callbacks precede the final physical/scope sample. Nothing
            // reads AX or calls stop between this document proof and paired input.
            effects.navigationPerformed = true; effects.restoration = "not_restored"
            let effect = hiddenControl.map({ CFEqual($0, target.disclosure) }) == true ? "hidden_track_view" : "stack_disclosure"
            if !effects.attempted.contains(effect) { effects.attempted.append(effect) }
            guard pair.postDown() else { return false }
            releaseUnverified = true
            // Complete only this preconstructed click. An AX read, await, sleep,
            // or another authorization here can strand Down inside Logic's loop.
            guard pair.postUp() else { return false }
            releaseUnverified = false
            completedClickFocus = (target, controls)
            return true
        }

        /// Posting the paired events does not mean Logic has processed them.
        /// Observe only the same held disclosure, with at most three attempts;
        /// subsequent capture/inverse authorization still requires full custody.
        private func observeCompletedClick(target: Disclosure, expectedValue: Int,
                                           stoppingWhen stop: @Sendable () -> Bool) async -> Bool {
            for attempt in 0..<3 {
                guard !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      let observed = value(target) else { return false }
                if observed == expectedValue { return true }
                guard attempt < 2 else { return false }
                do { try await Task.sleep(for: .milliseconds(25)) }
                catch { return false }
            }
            return false
        }

        func expand(stoppingWhen stop: @Sendable () -> Bool) async {
            exposure = .init(header: header, disclosure: disclosure, runtime: logic, originalHeaders: originalHeaders,
                hiddenViewWindow: hiddenControl == nil ? nil : window)
            var beforeHeaders = originalHeaders
            while let target = pending.first {
                guard await click(target: target, expectedHeaders: beforeHeaders, expectedValue: 0, stoppingWhen: stop) else {
                    effects.reason = releaseUnverified ? "stack_mouse_release_unverified" : "stack_expansion_unverified"
                    return
                }
                guard await observeCompletedClick(target: target, expectedValue: 1, stoppingWhen: stop) else {
                    effects.reason = "stack_expansion_unverified"; return
                }
                // Preserve the held-control observation even if a later scope
                // check refuses capture or inverse authority.
                let effect = hiddenControl.map({ CFEqual($0, target.disclosure) }) == true ? "hidden_track_view" : "stack_disclosure"
                if !effects.changed.contains(effect) { effects.changed.append(effect) }
                guard case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: logic,
                        observingExposure: forwardExposure),
                      same(headers.filter { row in beforeHeaders.contains { CFEqual($0, row) } }, beforeHeaders) else {
                    effects.reason = "stack_expansion_unverified"; return
                }
                guard acceptHeldGestureFocus(target),
                      await owned(target: target, expectedHeaders: headers, expectedValue: 1, stoppingWhen: stop) else {
                    exposure?.end()
                    effects.reason = "stack_navigation_ownership_lost"; return
                }
                if !acquired.isEmpty,
                   exposure?.retainAcquiredDisclosure(header: target.header, disclosure: target.disclosure) != true {
                    effects.reason = "stack_navigation_ownership_lost"; return
                }
                acquired.append(.init(target: target, beforeHeaders: beforeHeaders, afterHeaders: headers))
                pending.removeFirst()
                expandedHeaders = headers
                let newlyExposed = headers.filter { row in !beforeHeaders.contains { CFEqual($0, row) } }
                guard let disclosureRead = Self.disclosureStates(in: newlyExposed, runtime: logic) else {
                    effects.reason = "stack_disclosure_unreadable"; return
                }
                let collapsed = disclosureRead.collapsed
                acquired[acquired.count - 1].revealedStacksWereClosed = disclosureRead.allStacksClosed
                guard collapsed.allSatisfy({ next in
                    !pending.contains(where: { CFEqual($0.header, next.header) || CFEqual($0.disclosure, next.disclosure) })
                        && !acquired.contains(where: { CFEqual($0.target.header, next.header) || CFEqual($0.target.disclosure, next.disclosure) })
                }) else {
                    effects.reason = "stack_navigation_ownership_lost"; return
                }
                pending.append(contentsOf: collapsed)
                beforeHeaders = headers
            }
        }

        /// Reuse the already collected physical rows and the exact owned disclosure deltas.
        /// No new scanner, ordinal/name join or AX access. The caller may publish these
        /// historical facts only after the inverse and independent restored-rail checks.
        func capturedDisclosureExposures(in tracks: [TrackState]?) -> [SessionPopulationObservation.HeldDisclosureExposure] {
            guard effects.reason == nil, pending.isEmpty, !restorationStarted,
                  let exposure, !exposure.hasEnded, !exposure.hasObservedLoss,
                  let headers = expandedHeaders, let tracks,
                  tracks.count == headers.count,
                  zip(tracks, headers).allSatisfy({ state, header in
                      state.physicalBinding.map { CFEqual($0.header, header) && CFEqual($0.window, window)
                          && $0.document.utf8.elementsEqual(document.utf8)
                          && ($0.exposure == nil || $0.exposure === exposure) } == true
                  }) else { return [] }
            func binding(_ header: AXUIElement) -> AXTrackBinding.Binding? {
                let matches = tracks.compactMap(\.physicalBinding).filter { CFEqual($0.header, header) }
                return matches.count == 1 ? matches.first : nil
            }
            var observations: [SessionPopulationObservation.HeldDisclosureExposure] = []
            for entry in acquired {
                // Hide View is a presentation toggle, not a stack/parent witness.
                if hiddenControl.map({ CFEqual($0, entry.target.disclosure) }) == true { continue }
                guard let stack = binding(entry.target.header) else { return [] }
                let exposed = entry.afterHeaders.filter { row in !entry.beforeHeaders.contains { CFEqual($0, row) } }
                let members = exposed.compactMap(binding)
                guard members.count == exposed.count else { return [] }
                // A leaf that became a stack after the deciding pass cannot
                // inherit its earlier direct-child qualifier. Reuse the actual
                // captured metadata; only our held descendant gestures explain
                // a closed stack becoming open during this acquisition.
                let directChildren = entry.revealedStacksWereClosed && exposed.allSatisfy { header in
                    guard let track = tracks.first(where: { $0.physicalBinding.map { CFEqual($0.header, header) } == true })
                    else { return false }
                    if acquired.contains(where: { CFEqual($0.target.header, header) }) {
                        return track.isStackHeader == true && track.stackCollapsed == false
                    }
                    return track.isStackHeader == false
                }
                if !members.isEmpty {
                    observations.append(.init(stack: stack, exposed: members,
                        revealedStacksWereClosed: directChildren))
                }
            }
            return observations
        }

        func restore(stoppingWhen stop: @Sendable () -> Bool) async -> SessionPopulationObservation.UIEffects {
            // Captured descendant authority ends before the first inverse gesture.
            // Cleanup is guarded by the separate held navigation facts below.
            exposure?.end()
            restorationStarted = true
            guard effects.navigationPerformed else { return effects }
            // Do not start another gesture while the earlier release is unverified.
            guard !releaseUnverified else { return effects }
            guard exposure?.hasObservedLoss != true else {
                effects.reason = effects.reason ?? "stack_navigation_ownership_lost"; return effects
            }
            if acquired.isEmpty, hiddenMenuPath != nil, let hiddenControl,
               effects.attempted.contains("hidden_track_view"), value((header, hiddenControl)) == 1 {
                if !effects.changed.contains("hidden_track_view") { effects.changed.append("hidden_track_view") }
                let target: Disclosure = (header, hiddenControl)
                guard case .read(let currentHeaders) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: logic),
                      await owned(target: target, expectedHeaders: currentHeaders, expectedValue: 1,
                        hiddenViewCleanup: true, stoppingWhen: stop),
                      isBoundHiddenMenuTarget(target), let leaf = hiddenMenuPath?.last,
                      !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      hiddenMenuActionBoundary(stoppingWhen: stop) else { return effects }
                // This ends no earlier loss and revives no row or snapshot.
                // Only presentation is inversed; no selection setter is used.
                _ = AXHelpers.performAction(leaf, kAXPressAction as String, runtime: logic.ax)
                guard await observeCompletedClick(target: target, expectedValue: 0, stoppingWhen: stop),
                      await owned(target: target, expectedHeaders: originalHeaders, expectedValue: 0,
                        hiddenViewCleanup: true, stoppingWhen: stop),
                      CFEqual(observedFocus, originalFocus) else { return effects }
                effects.restoration = "restored"
                return effects
            }
            guard expandedHeaders != nil, !acquired.isEmpty else {
                effects.reason = effects.reason ?? "stack_navigation_ownership_lost"; return effects
            }
            while let entry = acquired.last {
                guard await owned(target: entry.target, expectedHeaders: entry.afterHeaders, expectedValue: 1, stoppingWhen: stop) else {
                    effects.reason = "stack_navigation_ownership_lost"; return effects
                }
                if acquired.count == 1, hiddenControl.map({ CFEqual($0, entry.target.disclosure) }) == true,
                   !CFEqual(observedFocus, originalFocus) {
                    // Hide View recycles header labels. Restore the original
                    // workspace while the accepted passive label is still held,
                    // after every stack inverse and before that final view inverse.
                    guard await restoreOriginalWorkspaceFocus(beforeHiddenViewInverse: true, stoppingWhen: stop) else {
                        effects.reason = effects.reason ?? "keyboard_focus_not_restored"; return effects
                    }
                }
                guard await click(target: entry.target, expectedHeaders: entry.afterHeaders, expectedValue: 1, stoppingWhen: stop) else {
                    effects.reason = releaseUnverified ? "stack_mouse_release_unverified" : "stack_restoration_unverified"
                    return effects
                }
                guard await observeCompletedClick(target: entry.target, expectedValue: 0, stoppingWhen: stop),
                      acceptHeldGestureFocus(entry.target),
                      await owned(target: entry.target, expectedHeaders: entry.beforeHeaders, expectedValue: 0, stoppingWhen: stop) else {
                    effects.reason = "stack_restoration_unverified"; return effects
                }
                acquired.removeLast()
            }
            let focusRestored: Bool
            if CFEqual(observedFocus, originalFocus) { focusRestored = true }
            else { focusRestored = await restoreOriginalWorkspaceFocus(stoppingWhen: stop) }
            effects.restoration = focusRestored ? "restored" : "partially_restored"
            if !focusRestored { effects.reason = effects.reason ?? "keyboard_focus_not_restored" }
            return effects
        }

        private func restoreOriginalWorkspaceFocus(beforeHiddenViewInverse: Bool = false,
                                                   stoppingWhen stop: @Sendable () -> Bool) async -> Bool {
            let target: Disclosure
            let expectedHeaders: [AXUIElement]
            let expectedValue: Int
            if beforeHiddenViewInverse {
                guard restorationStarted, acquired.count == 1, let entry = acquired.first,
                      hiddenControl.map({ CFEqual($0, entry.target.disclosure) }) == true,
                      isBoundHiddenMenuTarget(entry.target), same(entry.beforeHeaders, originalHeaders) else { return false }
                target = entry.target; expectedHeaders = entry.afterHeaders; expectedValue = 1
            } else {
                guard acquired.isEmpty else { return false }
                target = (header, disclosure); expectedHeaders = originalHeaders; expectedValue = 0
            }
            guard !releaseUnverified, let originalWorkspacePath,
                  permitsHeldFocusRestoration(),
                  await owned(target: target, expectedHeaders: expectedHeaders, expectedValue: expectedValue, stoppingWhen: stop),
                  let path = Self.workspacePath(originalFocus, in: window, ax: logic.ax, permitsContainer: hiddenControl != nil), same(path, originalWorkspacePath),
                  logic.ax.attributeIsSettable(originalFocus, kAXFocusedAttribute as String) == true,
                  let current: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(current, observedFocus), permitsHeldFocusRestoration(), !stop(),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  focusRestorationActionBoundary(stoppingWhen: stop) else { return false }
            // This is the original physical workspace, not a key, coordinate or
            // a newly discovered focus target. Never overwrite foreign/editor focus.
            if !effects.attempted.contains("keyboard_focus_restoration") { effects.attempted.append("keyboard_focus_restoration") }
            guard AXHelpers.setAttribute(originalFocus, kAXFocusedAttribute as String,
                                         NSNumber(value: true), runtime: logic.ax) else { return false }
            for attempt in 0..<3 {
                guard !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax)
                else { return false }
                if CFEqual(focus, originalFocus) {
                    observedFocus = focus
                    guard await owned(target: target, expectedHeaders: expectedHeaders, expectedValue: expectedValue, stoppingWhen: stop),
                          let path = Self.workspacePath(originalFocus, in: window, ax: logic.ax, permitsContainer: hiddenControl != nil), same(path, originalWorkspacePath)
                    else { effects.reason = effects.reason ?? "stack_navigation_ownership_lost"; return false }
                    return true
                }
                guard CFEqual(focus, observedFocus), attempt < 2 else { return false }
                do { try await Task.sleep(for: .milliseconds(25)) }
                catch { return false }
            }
            return false
        }

        private func focusRestorationActionBoundary(stoppingWhen stop: @Sendable () -> Bool) -> Bool {
            // Even the stop callback consults held focus. Sample the document
            // and windows after every deciding callback/read, with no further
            // AX read or stop callback between this boundary and the setter.
            guard !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  logic.logicProPID() == pid,
                  let currentApp = AXLogicProElements.appRoot(runtime: logic), CFEqual(app, currentApp),
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(focus, observedFocus),
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax),
                  CFEqual(main, window), CFEqual(focusedWindow, window),
                  AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
                  case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  currentDocument.utf8.elementsEqual(document.utf8) else { return false }
            return true
        }

        private func permitsHeldFocusRestoration() -> Bool {
            if permitsHeldPassiveHeaderFocus() { return true }
            // The final paired inverse can leave focus on its exact disclosure
            // or original header. Admit only that completed, accepted, collapsed target
            // for restoring the original workspace; owned() and the final action
            // boundary still verify the full scope before the focus setter.
            if !releaseUnverified, restorationStarted, acquired.isEmpty, hiddenControl == nil,
               let completed = completedClickFocus,
               CFEqual(completed.target.header, header), CFEqual(completed.target.disclosure, disclosure),
               let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
               CFEqual(focus, observedFocus),
               (CFEqual(focus, disclosure)
                && AXHelpers.getRole(focus, runtime: logic.ax) == kAXDisclosureTriangleRole as String)
                    || isHeldHeaderRestorationOrigin(focus),
               AXLogicProElements.heldTrackDisclosureValue(header: header, disclosure: disclosure, runtime: logic) == 0,
               let finalFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
               CFEqual(finalFocus, focus) { return true }
            guard let hiddenControl, completedClickFocus.map({ CFEqual($0.target.disclosure, hiddenControl) }) == true,
                  let current: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax)
            else { return false }
            return CFEqual(current, hiddenControl) && CFEqual(observedFocus, hiddenControl)
        }

        private func isHeldHeaderRestorationOrigin(_ focus: AXUIElement) -> Bool {
            guard CFEqual(focus, header),
                  AXHelpers.getRole(focus, runtime: logic.ax) == kAXLayoutItemRole as String,
                  let parent: AXUIElement = AXHelpers.getAttribute(header, kAXParentAttribute as String, runtime: logic.ax),
                  CFEqual(parent, rail),
                  let owner: AXUIElement = AXHelpers.getAttribute(header, kAXWindowAttribute as String, runtime: logic.ax),
                  CFEqual(owner, window),
                  case .success(let rows) = AXHelpers.childrenResult(rail, runtime: logic.ax),
                  rows.filter({ CFEqual($0, header) }).count == 1,
                  noEditingAttribute(header, kAXInsertionPointLineNumberAttribute as String),
                  noEditingAttribute(header, kAXSelectedTextRangeAttribute as String) else { return false }
            return true
        }

        /// A completed click may focus its held target. Corroborate that limited
        /// effect before accepting capture or authorizing another click.
        private func acceptHeldGestureFocus(_ target: Disclosure) -> Bool {
            guard let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(focus, observedFocus) || CFEqual(focus, originalFocus)
                    || CFEqual(focus, target.disclosure) || CFEqual(focus, target.header)
                    || (completedClickFocus.map { CFEqual($0.target.header, target.header)
                        && CFEqual($0.target.disclosure, target.disclosure) } == true
                        && permitsHeldPassiveHeaderFocus()) else { return false }
            if let completed = completedClickFocus,
               completed.controls.filter({ CFEqual($0.element, focus) }).count == 1, permitsHeldPassiveHeaderFocus() {
                acceptedPassiveClickFocus = completed
            } else if !CFEqual(focus, observedFocus) {
                acceptedPassiveClickFocus = nil
            }
            if !CFEqual(focus, observedFocus), !effects.changed.contains("keyboard_focus") { effects.changed.append("keyboard_focus") }
            observedFocus = focus
            return true
        }

        func matchesRestoredTracks(_ tracks: [TrackState]?) -> Bool {
            guard let tracks, tracks.count == originalHeaders.count else { return false }
            return zip(tracks, originalHeaders).allSatisfy { row, header in
                row.physicalBinding.map { CFEqual($0.header, header) && $0.exposure == nil } == true
            }
        }
    }

    // MARK: - Verified track sort (#448)

    /// Four complete census attempts, with a pause between them.
    private static let trackSortSettleAttempts = 4
    private static let trackSortSettlePollMicroseconds: UInt32 = 20_000

    /// Whether an observation of the post-sort order may be accepted as settled.
    ///
    /// Two conditions, and the first is the one #757 was missing. An order still equal to the
    /// pre-sort order has not landed yet — `TrackSortVerifier.execute` refuses
    /// `beforeOrder == expectedOrder` as unobservable, so wherever State A is reachable the
    /// arrangement must move, and "unchanged" can never be the settled answer to a sort that is
    /// going to succeed. The second is the original rule: two consecutive identical reads.
    ///
    /// `internal` rather than folded into the loop because a rule that decides the verdict and
    /// cannot be reached from a test is how the previous one survived to a live drive.
    static func trackSortObservationIsSettled(
        current: [String],
        previous: [String]?,
        before: [String]
    ) -> Bool {
        current != before && previous == current
    }

    /// Drives the measured Track > Sort Tracks By leaf and verifies the complete
    /// post-write arrangement order. This path must not reuse the cache: the
    /// poller can legitimately still hold the pre-sort rail while this mutation
    /// needs the two reads that bracket its own menu press.
    static func defaultSortTracks(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        guard let criterionRaw = params["criterion"],
              let criterion = TrackSortCriterion(rawValue: criterionRaw) else {
            return trackSortStateC(
                .invalidParams,
                criterion: params["criterion"],
                reason: "unknown_sort_criterion",
                hint: "sort_verified requires one of: \(TrackSortCriterion.allCases.map(\.rawValue).joined(separator: ", "))"
            )
        }
        guard let expectedOrder = decodeTrackSortExpectedOrder(params["expected_order_json"]) else {
            return trackSortStateC(
                .invalidParams,
                criterion: criterion.rawValue,
                reason: "expected_order_invalid",
                hint: "sort_verified requires expected_order as a non-empty array of unique track_ref values."
            )
        }
        guard !Task.isCancelled else {
            return trackSortRefusal(.cancelled, criterion: criterion, extras: [:])
        }

        var beforeTracks: [TrackState]?
        var settled: (order: [String], tracks: [TrackState])?
        var ambiguousNames: [String]?
        var afterFailure: (stage: String, status: String)?
        var actuatedMenuItem: TrackSortVerifier.ActuatedMenuItem?
        var menuPressReportedSuccess: Bool?
        // Resolve the menu before acquiring the one complete pre-sort census.
        // The action still verifies the exact leaf and approval at the press.
        func refuse(_ reason: TrackSortVerifier.Refusal) -> ChannelResult {
            trackSortRefusal(reason, criterion: criterion, extras: [:])
        }
        // Census walks move the rail's scrollbar, and Logic scrolls it itself after a
        // sort. Restore the user's position once, after the last read of the operation.
        let savedScroll = trackSortUserScroll(runtime: runtime)
        defer { if let savedScroll { restoreTrackSortScroll(savedScroll, runtime: runtime) } }
        let locale: String
        switch AXLogicProElements.logicUILocaleIdentifierRead(runtime: runtime) {
        case .locale(let observed):
            locale = observed
        case .absent:
            return refuse(.unmeasuredLocale("unknown"))
        case .unreadable(let stage, let status):
            return refuse(.menuReadFailed(stage: stage, status: status))
        }
        guard let measuredLabel = criterion.menuTitle(for: locale) else {
            return refuse(.unmeasuredLocale(locale))
        }
        let item: AXUIElement
        switch AXLogicProElements.menuItemRead(
            labelPath: [
                AXLocalePolicy.sortTracksMenuPath.bar,
                AXLocalePolicy.sortTracksMenuPath.item,
                criterion.label,
            ],
            runtime: runtime
        ) {
        case .found(let found):
            item = found
        case .absent:
            return refuse(.criterionLabelMissing(measuredLabel))
        case .unreadable(let stage, let status):
            return refuse(.menuReadFailed(stage: stage, status: status))
        }
        switch AXHelpers.getAttributeResult(
            item, kAXEnabledAttribute as String, runtime: runtime.ax
        ) as Result<Bool?, AXHelpers.AXStatusError> {
        case .success(.some(true)): break
        case .success(.some(false)): return refuse(.disabledMenuItem(measuredLabel))
        case .failure(let error) where !error.isDefinitiveAbsence:
            return refuse(.menuReadFailed(stage: "AXMenuItem.AXEnabled", status: error.diagnosticLabel))
        default: return refuse(.enabledStateUnavailable(measuredLabel))
        }
        guard !Task.isCancelled else { return refuse(.cancelled) }

        let beforeRead: TrackSortStateRead
        switch strictTrackSortStateRead(runtime: runtime) {
        case .read(let read):
            beforeRead = read
        case .populationGap(let gap):
            return trackSortStateC(.readbackUnavailable, criterion: criterion.rawValue,
                reason: "before_order_unreadable", hint: "The full track order could not be verified before sorting.",
                extras: ["next_step": gap.rawValue])
        case .unavailable, .identityChanged:
            return trackSortStateC(
                .readbackUnavailable,
                criterion: criterion.rawValue,
                reason: "before_order_unreadable",
                hint: "sort_verified refused before the menu action because the full track order could not be read."
            )
        case .unreadable(let stage, let status):
            return trackSortStateC(
                .readbackUnavailable,
                criterion: criterion.rawValue,
                reason: "before_order_read_failed",
                hint: "sort_verified refused before the menu action because \(stage) could not be read (\(status)).",
                extras: ["read_failure_stage": stage, "read_failure_status": status]
            )
        case .stackStateUnreadable(let index, let name):
            return trackSortStateC(
                .readbackUnavailable,
                criterion: criterion.rawValue,
                reason: "track_stack_state_unreadable",
                hint: "sort_verified refused before the menu action because track \(index) ('\(name)') could not prove whether its stack is expanded.",
                extras: ["unreadable_stack": ["index": index, "name": name]]
            )
        case .expandedStack(let index, let name):
            return trackSortStateC(
                .invalidParams,
                criterion: criterion.rawValue,
                reason: "expanded_track_stack",
                hint: "sort_verified requires flat tracks. Visible row order cannot verify stack membership.",
                extras: ["expanded_stack": ["index": index, "name": name]]
            )
        case .collapsedStack(let index, let name):
            return trackSortStateC(
                .invalidParams,
                criterion: criterion.rawValue,
                reason: "collapsed_track_stack",
                hint: "sort_verified terminated before the menu action because track \(index) ('\(name)') is a collapsed stack and the complete track order is not observable.",
                extras: ["collapsed_stack": ["index": index, "name": name]]
            )
        }
        beforeTracks = beforeRead.tracks
        let beforeOrder = trackSortBeforeOrder(
            tracks: beforeRead.tracks,
            expectedOrder: expectedOrder
        )
        guard case .matched(let beforeReferences) = beforeOrder else {
            switch beforeOrder {
            case .missing(let missing):
                return trackSortStateC(
                    .staleTargetReference,
                    criterion: criterion.rawValue,
                    reason: "expected_order_track_refs_not_in_before_order",
                    hint: "sort_verified terminated before the menu action because expected_order names references outside the current pre-sort order: \(missing.joined(separator: ", ")).",
                    extras: ["missing_track_refs": missing]
                )
            case .ambiguous(let references):
                return trackSortStateC(
                    .staleTargetReference,
                    criterion: criterion.rawValue,
                    reason: "duplicate_name_reference_identity_unprovable",
                    hint: "sort_verified terminated before the menu action because duplicate track names have no issued per-track identity beyond index and name.",
                    extras: ["ambiguous_track_refs": references, "observed_names_before": beforeRead.tracks.map(\.name)]
                )
            case .matched:
                preconditionFailure("The matched case is handled by the guard")
            }
        }
        func undoItem() -> AXUIElement? {
            AXLogicProElements.menuItem(identifier: "undo:", inMenuBar: AXLocalePolicy.editMenuBar, runtime: runtime)
        }
        let undoBefore = criterion == .trackName ? undoItem().flatMap { AXHelpers.getTitle($0, runtime: runtime.ax) } : nil
        func run(_ criterion: TrackSortCriterion, item: AXUIElement) -> TrackSortVerifier.Outcome {
            return TrackSortVerifier.execute(
                criterion: criterion,
                expectedOrder: expectedOrder.map(\.reference),
                before: {
                    .read(beforeReferences)
                },
                actuate: {
                    let observedLabel: String
                    switch AXHelpers.getAttributeResult(
                        item, kAXTitleAttribute as String, runtime: runtime.ax
                    ) as Result<String?, AXHelpers.AXStatusError> {
                    case .success(.some(let title)) where !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                        observedLabel = title
                    case .success(.some), .success(.none):
                        return .criterionUnverified("unknown")
                    case .failure(let error) where error.isDefinitiveAbsence:
                        return .criterionUnverified("unknown")
                    case .failure(let error):
                        return .menuReadFailed(stage: "AXMenuItem.AXTitle", status: error.diagnosticLabel)
                    }
                    guard let observedCriterion = TrackSortCriterion.measuredCriterion(
                        forObservedMenuItemLabel: observedLabel,
                        localeIdentifier: locale
                    ) else {
                        return .criterionUnverified(observedLabel)
                    }
                    let observedItem = TrackSortVerifier.ActuatedMenuItem(
                        localizedLabel: observedLabel,
                        criterion: observedCriterion
                    )
                    guard observedCriterion == criterion else {
                        return .criterionMismatch(observedItem)
                    }
                    switch AXHelpers.getAttributeResult(
                        item, kAXEnabledAttribute as String, runtime: runtime.ax
                    ) as Result<Bool?, AXHelpers.AXStatusError> {
                    case .success(.some(true)):
                        break
                    case .success(.some(false)):
                        return .disabledMenuItem(observedLabel)
                    case .success(.none):
                        return .enabledStateUnavailable(observedLabel)
                    case .failure(let error) where error.isDefinitiveAbsence:
                        return .enabledStateUnavailable(observedLabel)
                    case .failure(let error):
                        return .menuReadFailed(stage: "AXMenuItem.AXEnabled", status: error.diagnosticLabel)
                    }
                    guard !Task.isCancelled else { return .cancelled }
                    // The census was decided before the menu reads. Renew it at the
                    // press so a structural change during that census cannot pass.
                    guard case .read(let renewed) = strictTrackSortStateRead(runtime: runtime, afterPress: actuatedMenuItem == nil ? nil : beforeRead),
                          trackSortReadsAgree(renewed, beforeRead, requireSameHeaders: actuatedMenuItem == nil) else {
                        return .menuReadFailed(stage: "track_census_renewal", status: "changed")
                    }
                    guard !Task.isCancelled else { return .cancelled }
                    // Approval (scope, transport, recording) is the last read before
                    // the press, for both the forward and the inverse sort.
                    if let approval = ApprovedSessionRepair.current, !approval.permitsSortLeaf() {
                        return .menuReadFailed(stage: "approved_sort_scope", status: "unavailable")
                    }
                    // The menu leaf does not expose a persistent "selected sort"
                    // attribute. Its own title is therefore the only trustworthy
                    // criterion witness: we record the title and its measured mapping
                    // from this exact element before sending AXPress.
                    actuatedMenuItem = observedItem
                    let pressSucceeded = AXHelpers.performAction(
                        item, kAXPressAction as String, runtime: runtime.ax
                    )
                    menuPressReportedSuccess = pressSucceeded
                    return pressSucceeded ? .actuated(observedItem) : .pressReportedFailure(observedItem)
                },
                after: {
                    // #757: an unchanged pair may precede the actual sort.
                    // Wait the full budget for a move. A failed census breaks
                    // continuity, so neither side of it can confirm the other.
                    afterFailure = nil
                    var previous: (order: [String], read: TrackSortStateRead)?
                    let originalNames = beforeRead.tracks.map(\.name)
                    for attempt in 1...trackSortSettleAttempts {
                        if attempt > 1 { usleep(trackSortSettlePollMicroseconds) }
                        guard !Task.isCancelled, !AXHelpers.requestDeadlineReached else {
                            afterFailure = ("settle", "interrupted")
                            return .unavailable
                        }
                        let prior = previous
                        previous = nil
                        let read: TrackSortStateRead
                        switch strictTrackSortStateRead(runtime: runtime, afterPress: beforeRead) {
                        case .read(let current):
                            read = current
                        case .identityChanged(let stage):
                            afterFailure = (stage, "changed")
                            return .unavailable
                        case .expandedStack, .collapsedStack:
                            afterFailure = ("track_stack", "not_flat")
                            return .unavailable
                        case .unreadable(let stage, let status):
                            afterFailure = (stage, status)
                            continue
                        case .stackStateUnreadable:
                            afterFailure = ("track_stack", "unreadable")
                            continue
                        case .populationGap(let gap):
                            afterFailure = ("track_population", gap.rawValue)
                            continue
                        case .unavailable:
                            afterFailure = ("track_census", "unavailable")
                            continue
                        }
                        let names = read.tracks.map(\.name)
                        guard let order = trackSortAfterOrder(afterNames: names, beforeNames: originalNames,
                                                             beforeReferences: beforeReferences) else {
                            afterFailure = ("track_identity", "names_changed")
                            if Set(names).count != names.count {
                                ambiguousNames = names
                                return .unavailable
                            }
                            continue
                        }
                        if let prior, trackSortReadsAgree(prior.read, read),
                           trackSortObservationIsSettled(current: order, previous: prior.order, before: beforeReferences)
                            || (attempt == trackSortSettleAttempts && order == beforeReferences && prior.order == order) {
                            settled = (order, read.tracks)
                            return .read(order)
                        }
                        previous = (order, read)
                    }
                    return .unavailable
                }
            )

        }
        var outcome = run(criterion, item: item)
        var attempted = actuatedMenuItem.map { [$0.criterion.rawValue] } ?? []
        // A header may display the channel strip name. Only a complete
        // unchanged order permits trying the second leaf. A different
        // permutation, even an unexpected one, is never sorted twice.
        if criterion == .trackName, case .uncertain(.afterOrderMismatch) = outcome,
           settled?.order == beforeReferences, beforeReferences != expectedOrder.map(\.reference),
           !Task.isCancelled, !AXHelpers.requestDeadlineReached,
           case .found(let instrument) = AXLogicProElements.menuItemRead(labelPath: [
                AXLocalePolicy.sortTracksMenuPath.bar, AXLocalePolicy.sortTracksMenuPath.item,
                TrackSortCriterion.instrumentName.label], runtime: runtime) {
            let first = settled
            settled = nil
            let second = run(.instrumentName, item: instrument)
            if case .refused = second {
                settled = first
            } else {
                attempted.append(TrackSortCriterion.instrumentName.rawValue)
                outcome = second
            }
        }
        var evidence = trackSortEvidence(
            criterion: criterion,
            expectedOrder: expectedOrder.map(\.reference),
            beforeOrder: beforeReferences,
            afterOrder: settled?.order,
            before: beforeTracks,
            after: settled?.tracks,
            actuatedMenuItem: actuatedMenuItem,
            menuPressReportedSuccess: menuPressReportedSuccess
        )
        evidence["criteria_pressed"] = attempted
        if case .uncertain(.afterOrderUnreadable) = outcome {
            evidence["read_failure_stage"] = afterFailure?.stage ?? "order_agreement"
            evidence["read_failure_status"] = afterFailure?.status ?? "no_consecutive_pair"
        }
        if let ambiguousNames {
            evidence["observed_names_after"] = ambiguousNames
            evidence["identity_error"] = "duplicate_track_names"
            evidence["hint"] = "Duplicate track names after sorting prevent matching each row to one original track reference."
        }
        if criterion == .trackName, case .uncertain(.afterOrderMismatch) = outcome,
           let wrong = settled, wrong.order != beforeReferences {
            // Undo only a new, specifically named sort in this project, and
            // only while the independently read wrong permutation still holds.
            evidence["order_restored"] = false
            if let undoBefore, let title = AXLocalePolicy.sortUndoTitle(locale), title != undoBefore,
               case .read(let now) = strictTrackSortStateRead(runtime: runtime, afterPress: beforeRead),
               CFEqual(now.window, beforeRead.window), now.document.utf8.elementsEqual(beforeRead.document.utf8),
               now.tracks.elementsEqual(wrong.tracks, by: { $0.name.utf8.elementsEqual($1.name.utf8) }),
               !AXLogicProElements.dialogPresent(runtime: runtime),
               let undo = undoItem(), menuItemShownEnabled(undo, runtime: runtime) == true,
               AXHelpers.getTitle(undo, runtime: runtime.ax) == title,
               !Task.isCancelled, !AXHelpers.requestDeadlineReached,
               ApprovedSessionRepair.current?.permitsSortLeaf() != false {
                evidence["undo_attempted"] = true
                _ = AXHelpers.performAction(undo, kAXPressAction as String, runtime: runtime.ax)
                var matched = false
                for _ in 0..<trackSortSettleAttempts {
                    usleep(trackSortSettlePollMicroseconds)
                    let sample = strictTrackSortStateRead(runtime: runtime, afterPress: beforeRead)
                    if case .identityChanged = sample { break }
                    guard case .read(let restored) = sample, trackSortReadsAgree(restored, beforeRead) else {
                        matched = false
                        continue
                    }
                    if matched {
                        evidence["order_restored"] = true
                        break
                    }
                    matched = true
                }
            }
        }
        switch outcome {
        case .verified:
            return .success(HonestContract.encodeStateA(extras: evidence))
        case .refused(let refusal):
            return trackSortRefusal(refusal, criterion: criterion, extras: evidence)
        case .uncertain(let uncertainty):
            return trackSortUncertain(uncertainty, extras: evidence)
        }
    }

    /// `allTrackHeaders()` intentionally returns an empty array for historic
    /// best-effort readers. A verified mutation cannot collapse unavailable or
    /// unreadable into that same empty value, so it uses the status-preserving
    /// rail reader and requires every row's identity to be readable.
    private struct TrackSortStateRead {
        let window: AXUIElement
        let document: String
        let tracks: [TrackState]
        let savedHeaders: [AXUIElement]?
    }

    private enum StrictTrackSortStateRead {
        case read(TrackSortStateRead)
        case identityChanged(String)
        case populationGap(SavedTrackRail.Gap)
        case unavailable
        case unreadable(stage: String, status: String)
        case stackStateUnreadable(index: Int, name: String)
        case expandedStack(index: Int, name: String)
        case collapsedStack(index: Int, name: String)
    }

    private enum TrackSortBeforeOrder {
        case matched([String])
        case missing([String])
        case ambiguous([String])
    }

    private static func strictTrackSortStateRead(runtime: AXLogicProElements.Runtime, afterPress original: TrackSortStateRead? = nil) -> StrictTrackSortStateRead {
        let window: AXUIElement
        switch AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime) {
        case .found(let resolved):
            if let original, !CFEqual(original.window, resolved) { return .identityChanged("arrange_window") }
            window = resolved
        case .absent:
            return original == nil ? .unavailable : .unreadable(stage: "arrange_window", status: "absent")
        case .unreadable(let stage, let status):
            return .unreadable(stage: stage, status: status)
        }
        guard case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              !document.isEmpty else {
            return original == nil ? .unavailable : .unreadable(stage: "AXDocument", status: "unavailable")
        }
        if let original, !original.document.utf8.elementsEqual(document.utf8) { return .identityChanged("AXDocument") }
        func failed(_ failure: TrackSortReadFailure, at stage: String) -> StrictTrackSortStateRead {
            if original != nil, case .unavailable = failure.read { return .unreadable(stage: stage, status: "unavailable") }
            return failure.read
        }
        let headers: [AXUIElement]
        switch trackSortRail(in: window, runtime: runtime) {
        case .success(let read): headers = read
        case .failure(let failure): return failed(failure, at: "track_rail")
        }
        let names: [String]
        var savedHeaders: [AXUIElement]?
        let page = singlePageEnd(headers, in: window, runtime: runtime, checking: {}, permittingRead: { !Task.isCancelled })
        let edited = original == nil ? SavedTrackRail.edited(window, runtime.ax) : nil
        // The saved file cannot prove the list between two steps of a repair: its renames are not saved yet (#1688).
        // The repair holds every row of the list it captured, and the same rows are the same list.
        let repaired = original == nil && ApprovedSessionRepair.current?.sortLeafHeaders.map { held in
            held.count == headers.count && zip(held, headers).allSatisfy { CFEqual($0, $1) }
        } == true
        let verifySaved = original?.savedHeaders != nil || edited == false || repaired
        func missingOrder(_ shown: Bool?) -> StrictTrackSortStateRead {
            if shown == false { return .populationGap(.hidden) }
            if edited == true { return .populationGap(.save) }
            for header in headers {
                guard !Task.isCancelled else { return .unavailable }
                if AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax).isStackHeader == true {
                    return .populationGap(.flat)
                }
                if readTrackHideButton(header, in: window, runtime: runtime) == true { return .populationGap(.hidden) }
            }
            return .populationGap(.order)
        }
        if page != nil || verifySaved {
            var observedView: Bool?
            let result = trackSortPage(headers, visible: headers, window: window, document: document, runtime: runtime,
                verifyOrder: { observed, shown in
                    observedView = shown
                    guard shown != false else { return false }
                    if let original, original.savedHeaders != nil {
                        // Logic can reuse row elements or replace the entire rail. Prove
                        // coverage here, then join the fresh names to the original refs
                        // in trackSortAfterOrder. A duplicate remains readable evidence.
                        guard original.tracks.count == observed.count, CFEqual(original.window, window),
                              original.document.utf8.elementsEqual(document.utf8),
                              headers.allSatisfy({ readTrackHideButton($0, in: window, runtime: runtime) != true })
                        else { return false }
                    } else {
                        if page != nil && shown == true { return true }
                        if repaired {
                            guard headers.allSatisfy({ readTrackHideButton($0, in: window, runtime: runtime) != true }) else { return false }
                        } else {
                            guard verifySaved, SavedTrackRail.matchesRail(headers, in: window, document: document,
                                runtime: runtime, expectedNames: observed) else { return false }
                        }
                    }
                    savedHeaders = headers
                    return true
                })
            switch result {
            case .success(let values): names = values
            case .failure(let failure):
                guard case .unavailable = failure.read else { return failure.read }
                guard observedView == true, page == nil, original?.savedHeaders == nil else { return missingOrder(observedView) }
                switch scrolledTrackSortCensus(headers, window: window, document: document, runtime: runtime) {
                case .success(let census): names = census
                case .failure(let failure): return failed(failure, at: "scroll_census")
                }
            }
            if savedHeaders != nil {
                guard case .success(let current) = trackSortRail(in: window, runtime: runtime),
                      current.elementsEqual(headers, by: { CFEqual($0, $1) }),
                      let first = headers.first,
                      let rail: AXUIElement = AXHelpers.getAttribute(first, kAXParentAttribute as String, runtime: runtime.ax),
                      SavedTrackRail.holds(headers, on: rail, ax: runtime.ax),
                      AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime)?.shown != false,
                      original != nil || repaired || SavedTrackRail.edited(window, runtime.ax) == false
                else { return original == nil ? .unavailable : .unreadable(stage: "saved_track_rail", status: "unavailable") }
            }
        } else {
            let shown = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime)?.shown
            guard shown == true else { return missingOrder(shown) }
            switch scrolledTrackSortCensus(headers, window: window, document: document, runtime: runtime) {
            case .success(let census): names = census
            case .failure(let failure): return failed(failure, at: "scroll_census")
            }
        }
        guard case .success(.some(let current)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              !current.isEmpty else {
            return original == nil ? .unavailable : .unreadable(stage: "AXDocument", status: "unavailable")
        }
        guard current.utf8.elementsEqual(document.utf8) else {
            return original == nil ? .unavailable : .identityChanged("AXDocument")
        }
        // A disclosure may appear while the last document read is in flight.
        // Recheck the actual rows of a single-page or saved census without
        // starting another window poll. Scrolled pages verify their own rows.
        if original != nil, page != nil || savedHeaders != nil {
            guard names.count == headers.count else { return .unreadable(stage: "track_count", status: "changed") }
            for (index, header) in headers.enumerated() {
                if let failure = sortShapeFailure(header, index: index, name: names[index], window: window,
                                                  document: document, runtime: runtime) { return failure }
            }
        }
        // Type help can move focus in Logic. The receipt only needs identity and shape.
        let tracks = names.enumerated().map { TrackState(id: $0.offset, name: $0.element, type: .unknown, isStackHeader: false) }
        return .read(.init(window: window, document: document, tracks: tracks, savedHeaders: savedHeaders))
    }

    /// Census steps stay on the calling thread; the failure carries AX handles
    /// and is never sent, so it is a plain value rather than a Sendable `Error`.
    private struct TrackSortReadFailure { let read: StrictTrackSortStateRead }
    private enum TrackSortStep<Value> {
        case success(Value)
        case failure(TrackSortReadFailure)
    }

    private static func trackSortRail(in window: AXUIElement,
                                      runtime: AXLogicProElements.Runtime) -> TrackSortStep<[AXUIElement]> {
        // A fresh, unique rail on every read: a competing Track Headers group
        // makes ownership ambiguous, whichever group was seen first.
        switch AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime, requiringUniqueRail: true) {
        case .read(let read) where !read.isEmpty: return .success(read)
        case .read, .unavailable: return .failure(.init(read: .unavailable))
        case .unreadable(let stage, let status): return .failure(.init(read: .unreadable(stage: stage, status: status)))
        }
    }

    private static func sortShapeFailure(_ header: AXUIElement, index: Int, name: String, window: AXUIElement,
                                         document: String, runtime: AXLogicProElements.Runtime) -> StrictTrackSortStateRead? {
        let stack = AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax)
        guard let isStack = stack.isStackHeader else { return .stackStateUnreadable(index: index, name: name) }
        guard isStack else { return nil }
        guard let collapsed = stack.collapsed else { return .stackStateUnreadable(index: index, name: name) }
        AXTrackBinding.contradictions?.record(window: window, header: header, document: document)
        return collapsed ? .collapsedStack(index: index, name: name) : .expandedStack(index: index, name: name)
    }

    /// Names and flat shapes of the `visible` rows of one fully read rail page,
    /// with hidden tracks shown or an independently verified complete rail.
    private static func trackSortPage(_ headers: [AXUIElement], visible: [AXUIElement], window: AXUIElement,
                                      document: String,
                                      runtime: AXLogicProElements.Runtime,
                                      verifyOrder: ([String], Bool?) -> Bool = { _, shown in shown == true }) -> TrackSortStep<[String]> {
        // Read each name once. The page witness compares the raw children to
        // these handles, so filtered or virtualized rows cannot form a census.
        var names: [String] = []
        for header in headers.reversed() {
            guard isSortHeader(header, runtime: runtime.ax),
                  case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax),
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.init(read: .unreadable(stage: "track_identity", status: "unreadable")))
            }
            names.append(name)
        }
        names.reverse()
        let view = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime)
        guard verifyOrder(names, view?.shown) else {
            return .failure(.init(read: .unavailable))
        }
        var page: [String] = []
        for (index, header) in headers.enumerated() where visible.contains(where: { CFEqual($0, header) }) {
            let name = names[index]
            if let failure = sortShapeFailure(header, index: index, name: name, window: window, document: document, runtime: runtime) {
                return .failure(.init(read: failure))
            }
            page.append(name)
        }
        return .success(page)
    }

    /// The rail's own vertical scroll: its header viewport and the workspace scrollbar
    /// that moves it. Located from these rows, never from another window or group.
    private static func trackSortScroll(_ headers: [AXUIElement], window: AXUIElement,
                                        runtime: AXLogicProElements.Runtime) -> (viewport: CGRect, scrollbar: AXUIElement)? {
        let ax = runtime.ax
        guard let first = headers.first,
              let rail: AXUIElement = AXHelpers.getAttribute(first, kAXParentAttribute as String, runtime: ax),
              let headerScroll: AXUIElement = AXHelpers.getAttribute(rail, kAXParentAttribute as String, runtime: ax),
              AXHelpers.getRole(headerScroll, runtime: ax) == kAXScrollAreaRole as String,
              let split: AXUIElement = AXHelpers.getAttribute(headerScroll, kAXParentAttribute as String, runtime: ax),
              case .success(let siblings) = AXHelpers.childrenResult(split, runtime: ax),
              siblings.filter({ CFEqual($0, headerScroll) }).count == 1,
              let viewport = trackSortFrame(headerScroll, runtime: runtime) else { return nil }
        var bars: [AXUIElement] = []
        for sibling in siblings where !CFEqual(sibling, headerScroll)
            && AXHelpers.getRole(sibling, runtime: ax) == kAXScrollAreaRole as String {
            guard case .success(let children) = AXHelpers.childrenResult(sibling, runtime: ax) else { return nil }
            guard children.contains(where: {
                AXHelpers.getRole($0, runtime: ax) == kAXGroupRole as String
                    && AXLocalePolicy.trackContentExplicit.matches(AXHelpers.getDescription($0, runtime: ax))
            }) else { continue }
            for child in children where AXHelpers.getRole(child, runtime: ax) == kAXScrollBarRole as String {
                guard let orientation: String = AXHelpers.getAttribute(child, kAXOrientationAttribute as String, runtime: ax)
                else { return nil }
                if orientation == kAXVerticalOrientationValue as String { bars.append(child) }
            }
        }
        guard bars.count == 1, let scrollbar = bars.first,
              let owner: AXUIElement = AXHelpers.getAttribute(scrollbar, kAXWindowAttribute as String, runtime: ax),
              CFEqual(owner, window) else { return nil }
        return (viewport, scrollbar)
    }

    private static func trackSortFrame(_ element: AXUIElement, runtime: AXLogicProElements.Runtime,
                                       allowZeroHeight: Bool = false) -> CGRect? {
        let geometry = AXHelpers.getNonHelpAttributes(element, [kAXPositionAttribute, kAXSizeAttribute] as [String],
            runtime: runtime.ax, permittingRead: { !Task.isCancelled })
        guard case .success(.some(let p)) = geometry[0], case .success(.some(let s)) = geometry[1],
              let point = AXHelpers.point(fromRawAttribute: p), let size = AXHelpers.size(fromRawAttribute: s),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 || (allowZeroHeight && size.height == 0) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func trackSortUserScroll(runtime: AXLogicProElements.Runtime) -> (scrollbar: AXUIElement, value: Double)? {
        guard case .found(let window) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
              case .success(let headers) = trackSortRail(in: window, runtime: runtime),
              let scroll = trackSortScroll(headers, window: window, runtime: runtime),
              let value = trackSortScrollValue(scroll.scrollbar, runtime: runtime) else { return nil }
        return (scroll.scrollbar, value)
    }

    /// Writes the saved value and polls (no fixed sleep) until it reads back
    /// exactly; Logic may still be settling its own post-sort scroll.
    private static func restoreTrackSortScroll(_ saved: (scrollbar: AXUIElement, value: Double),
                                               runtime: AXLogicProElements.Runtime) {
        for _ in 0..<20 {
            if let current = trackSortScrollValue(saved.scrollbar, runtime: runtime), abs(current - saved.value) < 1e-9 { return }
            AXHelpers.setAttribute(saved.scrollbar, kAXValueAttribute as String, NSNumber(value: saved.value), runtime: runtime.ax)
            usleep(5_000)
        }
    }

    private static func trackSortScrollValue(_ scrollbar: AXUIElement, runtime: AXLogicProElements.Runtime) -> Double? {
        guard case .success(.some(let value)) = AXHelpers.getAttributeResult(scrollbar, kAXValueAttribute as String,
                runtime: runtime.ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
              value.doubleValue.isFinite, (0...1).contains(value.doubleValue) else { return nil }
        return value.doubleValue
    }

    /// A rail longer than its viewport is complete only when every row was seen
    /// fully inside the viewport, from the top end (value 0) to the bottom end
    /// (value 1), with each page overlapping the rows already seen and agreeing
    /// with them. Logic may virtualize or recycle rows, so pages join on the
    /// unique names they show, never on handles. A row that changes while the
    /// walk passes it breaks that agreement; the next census read catches a
    /// change behind the walk. The original scroll position is restored.
    private static func scrolledTrackSortCensus(_ initial: [AXUIElement], window: AXUIElement, document: String,
                                                runtime: AXLogicProElements.Runtime) -> TrackSortStep<[String]> {
        let unavailable = TrackSortReadFailure(read: .unavailable)
        guard let scroll = trackSortScroll(initial, window: window, runtime: runtime),
              case .success(.some(let enabled)) = AXHelpers.getAttributeResult(scroll.scrollbar,
                kAXEnabledAttribute as String, runtime: runtime.ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
              enabled.doubleValue == 1,
              trackSortScrollValue(scroll.scrollbar, runtime: runtime) != nil else { return .failure(unavailable) }
        // The caller restores the user's position once, after the whole operation.
        func move(to position: Double) -> Bool {
            !Task.isCancelled
                && AXHelpers.setAttribute(scroll.scrollbar, kAXValueAttribute as String, NSNumber(value: position), runtime: runtime.ax)
                && trackSortScrollValue(scroll.scrollbar, runtime: runtime).map({ abs($0 - position) < 1e-9 }) == true
        }
        // Cheapest complete proof when Logic exposes every row: the same handles,
        // in the same order, at the top end and at the bottom end, with the first
        // row fully shown at the top and the last row fully shown at the bottom.
        // Nothing can sit above the top end or below the bottom end, and an
        // unchanged contiguous handle list leaves no room for an unexposed row.
        func rowFrames(_ headers: [AXUIElement]) -> [CGRect]? {
            var frames: [CGRect] = []
            for header in headers {
                guard let frame = trackSortFrame(header, runtime: runtime),
                      frames.last.map({ $0.maxY <= frame.minY }) ?? true else { return nil }
                frames.append(frame)
            }
            return frames
        }
        func sameHandles(_ a: [AXUIElement], _ b: [AXUIElement]) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy { CFEqual($0, $1) }
        }
        // One fresh rail discovery opens the census (the caller's) and one closes
        // it; in between, the same rail's own children are read directly.
        func railRows() -> [AXUIElement]? {
            guard let rail: AXUIElement = AXHelpers.getAttribute(initial[0], kAXParentAttribute as String, runtime: runtime.ax),
                  case .success(let rows) = AXHelpers.childrenResult(rail, runtime: runtime.ax),
                  sameHandles(rows, initial) else { return nil }
            return rows
        }
        func endpointCensus() -> TrackSortStep<[String]>? {
            guard move(to: 0), let top = railRows(),
                  let topFrames = rowFrames(top), let first = topFrames.first, scroll.viewport.contains(first)
            else { return nil }
            // Recycled handles can lose a disclosure or change identity on scroll.
            // Capture the top proof while it is still observable.
            let start = trackSortPage(top, visible: top, window: window, document: document, runtime: runtime)
            guard case .success(let original) = start else { return start }
            guard move(to: 1), let bottom = railRows(), sameHandles(top, bottom),
                  let bottomFrames = rowFrames(bottom), let last = bottomFrames.last, scroll.viewport.contains(last),
                  let current = trackSortScroll(bottom, window: window, runtime: runtime),
                  CFEqual(current.scrollbar, scroll.scrollbar), current.viewport == scroll.viewport
            else { return nil }
            let names = trackSortPage(bottom, visible: bottom, window: window, document: document, runtime: runtime)
            if case .failure = names { return names }
            guard case .success(let read) = names, Set(read).count == read.count,
                  original.elementsEqual(read, by: { $0.utf8.elementsEqual($1.utf8) }),
                  case .success(let renewed) = trackSortRail(in: window, runtime: runtime), sameHandles(renewed, bottom)
            else { return .failure(unavailable) }
            return .success(read)
        }
        if let complete = endpointCensus() { return complete }
        // Virtualized or recycled rows: walk every page.
        func page(at position: Double) -> TrackSortStep<[String]> {
            guard move(to: position) else { return .failure(unavailable) }
            let headers: [AXUIElement]
            switch trackSortRail(in: window, runtime: runtime) {
            case .success(let read): headers = read
            case .failure(let failure): return .failure(failure)
            }
            guard let current = trackSortScroll(headers, window: window, runtime: runtime),
                  CFEqual(current.scrollbar, scroll.scrollbar), current.viewport == scroll.viewport else { return .failure(unavailable) }
            var visible: [AXUIElement] = []
            var lastY = -CGFloat.infinity
            for header in headers {
                guard let frame = trackSortFrame(header, runtime: runtime) else { return .failure(unavailable) }
                guard frame.minY >= lastY else { return .failure(unavailable) }
                lastY = frame.maxY
                if scroll.viewport.contains(frame) { visible.append(header) }
            }
            guard !visible.isEmpty else { return .failure(unavailable) }
            let names = trackSortPage(headers, visible: visible, window: window, document: document, runtime: runtime)
            if case .failure = names { return names }
            guard case .success(let read) = names, Set(read).count == read.count,
                  trackSortScrollValue(scroll.scrollbar, runtime: runtime).map({ abs($0 - position) < 1e-9 }) == true
            else { return .failure(unavailable) }
            return .success(read)
        }
        var census: [String]
        switch page(at: 0) {
        case .success(let first): census = first
        case .failure(let failure): return .failure(failure)
        }
        var position = 0.0, step = 1.0
        for _ in 0..<4096 where position < 1 {
            let next = min(1, position + step)
            let shown: [String]
            switch page(at: next) {
            case .success(let read): shown = read
            case .failure(let failure): return .failure(failure)
            }
            guard let start = census.firstIndex(of: shown[0]) else {
                // The step skipped rows: no overlap joins this page. Narrow it.
                step /= 2
                guard step > 1e-6 else { return .failure(unavailable) }
                continue
            }
            let seen = census[start...]
            guard shown.starts(with: seen) || seen.starts(with: shown) else { return .failure(unavailable) }
            census.append(contentsOf: shown.dropFirst(seen.count))
            guard Set(census).count == census.count else { return .failure(unavailable) }
            position = next
        }
        guard position == 1 else { return .failure(unavailable) }
        return .success(census)
    }

    private static func trackSortReadsAgree(_ lhs: TrackSortStateRead, _ rhs: TrackSortStateRead,
                                           requireSameHeaders: Bool = false) -> Bool {
        CFEqual(lhs.window, rhs.window) && lhs.document.utf8.elementsEqual(rhs.document.utf8)
            && lhs.tracks.count == rhs.tracks.count
            && (lhs.savedHeaders == nil) == (rhs.savedHeaders == nil)
            && (!requireSameHeaders || zip(lhs.savedHeaders ?? [], rhs.savedHeaders ?? []).allSatisfy { CFEqual($0, $1) })
            && zip(lhs.tracks, rhs.tracks).allSatisfy { $0.name.utf8.elementsEqual($1.name.utf8) }
    }

    private static func isSortHeader(_ header: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        guard case .success(.some(let role)) = AXHelpers.getAttributeResult(
            header, kAXRoleAttribute as String, runtime: runtime
        ) as Result<String?, AXHelpers.AXStatusError> else { return false }
        return role == kAXLayoutItemRole as String
    }

    private static func decodeTrackSortExpectedOrder(_ raw: String?) -> [TrackSortExpectedTrack]? {
        guard let raw,
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([TrackSortExpectedTrack].self, from: data),
              !decoded.isEmpty,
              decoded.allSatisfy({
                  !$0.reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && $0.beforeIndex >= 0
                      && !$0.beforeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }),
              Set(decoded.map(\.reference)).count == decoded.count else {
            return nil
        }
        return decoded
    }

    /// TargetDescriptor currently issues only `(index, name)` for a track. That
    /// is not an identity when any name is duplicated: an out-of-band swap or
    /// delete/recreate can leave both fields unchanged. Refuse those projects
    /// rather than silently rebind a reference to whichever same-named header
    /// now occupies its old index.
    private static func trackSortBeforeOrder(
        tracks: [TrackState],
        expectedOrder: [TrackSortExpectedTrack]
    ) -> TrackSortBeforeOrder {
        guard expectedOrder.count == tracks.count else {
            return .missing(expectedOrder.map(\.reference))
        }
        let duplicateNames = Set(
            Dictionary(grouping: tracks, by: \.name)
                .filter { $0.value.count > 1 }
                .keys
        )
        if !duplicateNames.isEmpty {
            return .ambiguous(expectedOrder.compactMap {
                duplicateNames.contains($0.beforeName) ? $0.reference : nil
            })
        }
        var order = Array(repeating: "", count: tracks.count)
        var missing: [String] = []
        for expected in expectedOrder {
            guard expected.beforeIndex < tracks.count,
                  tracks[expected.beforeIndex].name.utf8.elementsEqual(expected.beforeName.utf8),
                  order[expected.beforeIndex].isEmpty else {
                missing.append(expected.reference)
                continue
            }
            order[expected.beforeIndex] = expected.reference
        }
        let unmatched = order.filter(\.isEmpty)
        guard missing.isEmpty, unmatched.isEmpty else {
            return .missing(missing.isEmpty ? expectedOrder.map(\.reference) : missing)
        }
        return .matched(order)
    }

    /// Recovers which reference each row holds AFTER the sort, by track name.
    ///
    /// This used to join on `AXUIElement` identity, guarded by a comment that called that an
    /// unmeasured assumption and predicted the failure would be Logic REPLACING a header object,
    /// costing us the identity and yielding State B. Driven live on Logic Pro 12.3 on 2026-09-03,
    /// the assumption fails the other way, which is worse: across a sort that demonstrably moved
    /// the rows, every after-element was `CFEqual` to the before-element at the SAME index while
    /// the names moved between them. Logic keeps the objects in place and swaps their content.
    ///
    /// An identity join therefore returns the identity permutation for every sort, `after_order`
    /// always equals `before_order`, and the comparison against the caller's expected order can
    /// only fail — so `sort_verified` could never award State A for any criterion.
    ///
    /// Names carry the join instead. That is sound here and only here: this operation has already
    /// refused a project whose track names are not unique, before any AX work. A duplicate name
    /// reaching this point means that guard did not hold, and is answered with `nil` (the caller's
    /// "unreadable") rather than an arbitrary pick.
    /// `internal`, not `private`: joining on names rather than element handles is what makes this
    /// decidable from values, and a rule that decides the verdict with no test is how the identity
    /// join survived to a live drive. See `Issue448TrackSortAfterOrderTests`.
    static func trackSortAfterOrder(
        afterNames: [String],
        beforeNames: [String],
        beforeReferences: [String]
    ) -> [String]? {
        guard afterNames.count == beforeNames.count,
              beforeReferences.count == beforeNames.count,
              Set(beforeNames).count == beforeNames.count else {
            return nil
        }
        var referenceByName: [Data: String] = [:]
        referenceByName.reserveCapacity(beforeNames.count)
        for (name, reference) in zip(beforeNames, beforeReferences) {
            guard referenceByName.updateValue(reference, forKey: Data(name.utf8)) == nil else {
                return nil
            }
        }
        var order: [String] = []
        order.reserveCapacity(afterNames.count)
        for name in afterNames {
            guard let reference = referenceByName.removeValue(forKey: Data(name.utf8)) else {
                return nil
            }
            order.append(reference)
        }
        return order
    }

    private static func trackSortEvidence(
        criterion: TrackSortCriterion,
        expectedOrder: [String],
        beforeOrder: [String]?,
        afterOrder: [String]?,
        before: [TrackState]?,
        after: [TrackState]?,
        actuatedMenuItem: TrackSortVerifier.ActuatedMenuItem?,
        menuPressReportedSuccess: Bool?
    ) -> [String: Any] {
        [
            "operation": "track.sort_verified",
            "criterion": criterion.rawValue,
            "actuated_criterion": actuatedMenuItem?.criterion.rawValue ?? NSNull(),
            "actuated_menu_item_label": actuatedMenuItem?.localizedLabel ?? NSNull(),
            "menu_press_reported_success": menuPressReportedSuccess ?? NSNull(),
            "write_attempted": actuatedMenuItem != nil,
            "expected_order": expectedOrder,
            "before_order": beforeOrder ?? NSNull(),
            "after_order": afterOrder ?? NSNull(),
            // Preserve the full public order read, not just its name projection.
            // `id` is the observed arrangement index, and the remaining fields
            // are the stable `logic://tracks` row shape that accompanied it.
            "before_tracks": before.map(trackSortTrackList) ?? NSNull(),
            "after_tracks": after.map(trackSortTrackList) ?? NSNull(),
            "before_track_count": before?.count ?? NSNull(),
            "after_track_count": after?.count ?? NSNull(),
        ]
    }

    private static func trackSortTrackList(_ tracks: [TrackState]) -> [[String: Any]] {
        tracks.map { track in
            [
                "id": track.id,
                "name": track.name,
                "type": track.type.rawValue,
                "is_stack_header": track.isStackHeader ?? NSNull(),
                "stack_collapsed": track.stackCollapsed ?? NSNull(),
            ]
        }
    }

    private static func trackSortStateC(
        _ error: HonestContract.FailureError,
        criterion: String?,
        reason: String,
        hint: String,
        extras: [String: Any] = [:]
    ) -> ChannelResult {
        var details = extras
        switch reason {
        case "duplicate_name_reference_identity_unprovable": details["next_step"] = "Give duplicate tracks unique names."
        case "collapsed_track_stack", "expanded_track_stack": details["next_step"] = SavedTrackRail.Gap.flat.rawValue
        case "before_order_unreadable" where details["next_step"] == nil: details["next_step"] = SavedTrackRail.Gap.order.rawValue
        default: break
        }
        details["operation"] = "track.sort_verified"
        if reason == "before_order_unreadable" {
            details["next_step"] = "Save the project, show hidden tracks and expand stacks. Fit all tracks in view before sorting."
        }
        details["criterion"] = criterion ?? NSNull()
        details["reason"] = reason
        details["write_attempted"] = false
        details["terminal"] = true
        details["terminal_scope"] = "mcp_request_only"
        details["human_intervention_required"] = false
        details["human_intervention_requests"] = 0
        details["human_dependent_transitions"] = 0
        details["safe_to_retry"] = false
        return .error(HonestContract.encodeStateC(error: error, hint: hint, extras: details))
    }

    private static func trackSortRefusal(
        _ refusal: TrackSortVerifier.Refusal,
        criterion: TrackSortCriterion,
        extras: [String: Any]
    ) -> ChannelResult {
        switch refusal {
        case .cancelled:
            return trackSortStateC(
                .readbackUnavailable,
                criterion: criterion.rawValue,
                reason: "cancelled",
                hint: "sort_verified cancelled before the criterion menu action; no AXPress was sent.",
                extras: extras
            )
        case .beforeOrderUnreadable:
            return trackSortStateC(
                .readbackUnavailable,
                criterion: criterion.rawValue,
                reason: "before_order_unreadable",
                hint: "sort_verified refused before the menu action because the full track order could not be read.",
                extras: extras
            )
        case .expectedOrderIsNotBeforeOrder:
            return trackSortStateC(
                .invalidParams,
                criterion: criterion.rawValue,
                reason: "expected_order_not_full_before_order",
                hint: "sort_verified expected_order must name each current track reference exactly once, so an unrelated order cannot certify a wrong sort.",
                extras: extras
            )
        case .unmeasuredLocale(let locale):
            return trackSortStateC(
                .elementNotFound,
                criterion: criterion.rawValue,
                reason: "unmeasured_locale_missing_sort_menu_measurement",
                hint: "sort_verified terminated because Track > Sort Tracks By has no qualified labels for Logic UI locale '\(locale)'.",
                extras: extras
            )
        case .criterionLabelMissing(let label):
            return trackSortStateC(
                .elementNotFound,
                criterion: criterion.rawValue,
                reason: "measured_criterion_label_absent",
                hint: "sort_verified expected the measured criterion label '\(label)' in the current Track > Sort Tracks By menu, but it was absent.",
                extras: extras
            )
        case .criterionUnverified(let label):
            return trackSortStateC(
                .elementNotFound,
                criterion: criterion.rawValue,
                reason: "actuated_criterion_unverified",
                hint: "sort_verified refused because the menu leaf title '\(label)' could not be mapped to a measured sort criterion.",
                extras: extras
            )
        case .criterionMismatch(let actual, let label):
            return trackSortStateC(
                .elementNotFound,
                criterion: criterion.rawValue,
                reason: "actuated_criterion_did_not_match_requested_criterion",
                hint: "sort_verified refused because menu leaf '\(label)' maps to '\(actual.rawValue)', not requested criterion '\(criterion.rawValue)'.",
                extras: extras
            )
        case .disabledMenuItem(let label):
            return trackSortStateC(
                .axWriteFailed,
                criterion: criterion.rawValue,
                reason: "sort_menu_item_disabled",
                hint: "sort_verified refused because the measured menu item '\(label)' was disabled; AXPress on a disabled item is not an action.",
                extras: extras
            )
        case .enabledStateUnavailable(let label):
            return trackSortStateC(
                .readbackUnavailable,
                criterion: criterion.rawValue,
                reason: "sort_menu_item_enabled_state_unreadable",
                hint: "sort_verified refused because the enabled state of menu item '\(label)' was unavailable; no AXPress was sent.",
                extras: extras
            )
        case .menuReadFailed(let stage, let status):
            return trackSortStateC(
                .readbackUnavailable,
                criterion: criterion.rawValue,
                reason: "sort_menu_read_failed",
                hint: "sort_verified refused because \(stage) could not be read (\(status)); no AXPress was sent.",
                extras: extras
            )
        }
    }

    private static func trackSortUncertain(
        _ uncertainty: TrackSortVerifier.Uncertainty,
        extras: [String: Any]
    ) -> ChannelResult {
        var details = extras
        details["write_attempted"] = true
        details["safe_to_retry"] = false
        switch uncertainty {
        case .afterOrderUnreadable:
            details["detail"] = "after_order_unreadable"
            details["project_state"] = "unknown"
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: details))
        case .afterOrderMismatch:
            details["detail"] = "after_order_did_not_match_requested_criterion"
            let unchanged = (extras["before_order"] as? [String]) == (extras["after_order"] as? [String])
            details["order_unchanged"] = unchanged
            let result = unchanged ? "Logic kept the original order." : "Logic produced a different order."
            details["hint"] = result + (extras["criterion"] as? String == "track_name"
                ? " Check the displayed names and expected_order against the observed order."
                : " Check expected_order against the observed order.")
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: details))
        case .alreadySortedCommandUnobservable:
            // The arrangement was read, four times, and matched the request. What cannot be read is
            // whether the menu command did anything, because a correct sort of a sorted project is
            // a no-op. `readbackUnavailable` said the opposite of what happened (#448).
            details["detail"] = "already_sorted_command_unobservable"
            details["order_unchanged"] = true
            details["hint"] = "The current order already matched expected_order and remained unchanged after the press."
            return .success(HonestContract.encodeStateB(reason: .noopUnobservable, extras: details))
        }
    }

    static func defaultGetSelectedTrack(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
        for (index, header) in headers.enumerated() {
            guard !AXHelpers.requestDeadlineReached else { return trackLookupInterrupted("track.get_selected") }
            if AXValueExtractors.extractSelectedState(header, runtime: runtime.ax) == true {
                let track = AXValueExtractors.extractTrackState(from: header, index: index, runtime: runtime.ax)
                return encodeResult(track)
            }
        }
        guard !AXHelpers.requestDeadlineReached else { return trackLookupInterrupted("track.get_selected") }
        return .error("No track is currently selected")
    }

    /// Brings the Mixer to `visible` with the control bar's Mixer button, which works from any focus and opens no
    /// menu (LB-137). Nil when the bar has no such button or it does not read; nothing was pressed then.
    private static func pressMixerButton(to visible: Bool, runtime: AXLogicProElements.Runtime) -> Press.Outcome? {
        guard let window = AXLogicProElements.mainWindow(runtime: runtime) else { return nil }
        guard case .found(let bar) = AXLogicProElements.controlBarResolution(in: window, runtime: runtime) else { return nil }
        let labels = AXLocalePolicy.controlBarMixerToggle
        let found = AXLogicProElements.controlBarCheckboxes(in: bar, runtime: runtime)
            .filter { AXLocalePolicy.elementMatches($0, labels, mode: .exactStrict, runtime: runtime.ax) }
        guard found.count == 1 else { return nil }
        return Press.reach(found[0], to: visible, within: 1_500_000, runtime: runtime.ax) {
            AXLogicProElements.readControlBarCheckboxValue(among: found, matching: labels, runtime: runtime)
        }
    }

    /// Logic redraws the control bar with the Mixer, so its button can be missing for a moment.
    /// Each try reads the button first and presses only while the Mixer still shows.
    private static func hideBorrowedMixer(runtime: AXLogicProElements.Runtime) async -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(150)) }
            if pressMixerButton(to: false, runtime: runtime)?.reached == true { return true }
        }
        return false
    }

    private static func mixerIsReadable(runtime: AXLogicProElements.Runtime) -> Bool {
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
              case .found(let mixer) = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime) else { return false }
        guard let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips else { return false }
        guard let rows = ToggleSelection(runtime: runtime) else { return false }
        // Use the same two proofs as selectViaMixerStrip before a borrowed Mixer is ready.
        let selected = rows.selected.indices.filter { rows.selected[$0] }
        if selected.count == 1, let current = ControlSelection.Mixer.read(runtime),
           CFEqual(current.owner, mixer), AXLogicProElements.filteredMixerTargets(selected[0], mixer: current, runtime: runtime) {
            return true
        }
        guard !selected.isEmpty, selected.allSatisfy({ strips.indices.contains($0) }) else { return false }
        if selected.count == 1 {
            if case .observed(let child) = AXMixerStripBinding.selectedChildRead(
                of: mixer, census: strips, runtime: runtime.ax), CFEqual(child, strips[selected[0]]) { return true }
            return AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer, census: strips, runtime: runtime,
                                                              requireUniqueMapping: true) == nil
        }
        if let children: [AXUIElement] = AXHelpers.getAttribute(
            mixer, kAXSelectedChildrenAttribute as String, runtime: runtime.ax),
           children.count == selected.count,
           selected.allSatisfy({ index in children.contains { CFEqual($0, strips[index]) } }) { return true }
        return AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer, census: strips, runtime: runtime,
                                                          requireUniqueMapping: true) == nil
    }

    /// Borrow the Mixer only for the operation that needs its strips. A button
    /// press we issued owns the inverse even if the strips never finish loading.
    private static func borrowingTrackMixer<Value: Sendable>(
        runtime: AXLogicProElements.Runtime, matchingSelection: Bool = true, controlLoan: Bool = false,
        selectingTrack: Bool = false,
        loan: ControlSelection.SelectionLoan? = nil,
        isolation: isolated (any Actor)? = #isolation, write: () async -> Value
    ) async -> (value: Value?, hidden: Bool?, reason: Any?) {
        var prior: (mixer: AXUIElement, strips: [AXUIElement])?
        var selectionWait: String? = selectingTrack ? "mixer_button_not_settled" : nil
        func ready() -> Bool {
            if selectingTrack {
                // A stack can leave the Mixer highlight behind. Wait for the project
                // population, then let the selection writer prove the mapping and
                // the written row's uniqueness. Unrelated twins need not be unique.
                selectionWait = "project_mixer_unreadable"
                guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                      case .found(let mixer) = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime),
                      let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(
                        in: mixer, runtime: runtime.ax)?.strips else { prior = nil; return false }
                selectionWait = "strips=\(strips.count) headers=unreadable"
                guard let rows = ToggleSelection(runtime: runtime) else { prior = nil; return false }
                selectionWait = "strips=\(strips.count) headers=\(rows.headers.count) population_not_settled"
                defer { prior = (mixer, strips) }
                guard strips.count >= rows.headers.count, let prior, CFEqual(prior.mixer, mixer),
                      prior.strips.elementsEqual(strips, by: { CFEqual($0, $1) }) else { return false }
                selectionWait = nil
                return true
            }
            if controlLoan {
                // A control can belong to a non-track strip. Require the same complete
                // population twice, then let the guard read the drawn selection.
                guard let live = ControlSelection.Mixer.read(runtime) else { prior = nil; return false }
                defer { prior = (live.owner, live.strips) }
                guard let prior, !live.strips.isEmpty, CFEqual(prior.mixer, live.owner) else { return false }
                return prior.strips.elementsEqual(live.strips, by: { CFEqual($0, $1) })
            }
            if matchingSelection { return mixerIsReadable(runtime: runtime) }
            // Automation and stacks need the redrawn strips; a stack makes its own selection. Match the same
            // live Mixer and ordered strip handles on two successive polls.
            let surface = AXTrackStackSurface(runtime: runtime)
            guard let rows = surface.rows(), let fresh = surface.mixerStrips(matching: rows) else {
                prior = nil
                return false
            }
            defer { prior = fresh }
            guard let previous = prior, CFEqual(previous.mixer, fresh.mixer) else { return false }
            return previous.strips.elementsEqual(fresh.strips, by: { CFEqual($0, $1) })
        }
        if let shown = pressMixerButton(to: true, runtime: runtime) {
            guard shown.pressed else { return (nil, nil, nil) }
            var result: Value?
            if shown.reached, await waitForEffect(2, ready) {
                result = await write()
            }
            if let loan, result != nil {
                await loan.retain { await hideBorrowedMixer(runtime: runtime) }
                return (result, nil, nil)
            }
            return (result, await hideBorrowedMixer(runtime: runtime), selectionWait)
        }
        let shown = decodedJSONObject(await defaultSetMixerVisibility(params: ["visible": "true"], runtime: runtime).message)
        guard shown?["before_visible"] as? Bool == false, shown?["after_visible"] as? Bool == true else {
            return (nil, nil, shown?["navigation_reason"])
        }
        var result: Value?
        if await waitForEffect(2, ready) { result = await write() }
        if let loan, result != nil {
            await loan.retain {
                channelResultIsVerified(await defaultSetMixerVisibility(params: ["visible": "false"], runtime: runtime))
            }
            return (result, nil, nil)
        }
        let hidden = channelResultIsVerified(await defaultSetMixerVisibility(params: ["visible": "false"], runtime: runtime))
        return (result, hidden, selectionWait)
    }

    static func trackMixerWrite(
        operation: String, runtime: AXLogicProElements.Runtime, controlLoan: Bool = false,
        isolation: isolated (any Actor)? = #isolation, unavailable: (() -> ChannelResult)? = nil,
        write: () async -> ChannelResult
    ) async -> ChannelResult {
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
              case .notFound = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime),
              !AXLogicProElements.dialogPresent(runtime: runtime) else { return await write() }
        // Showing the Mixer can dismiss an unrelated popup before the strip
        // gets a chance to establish its own empty baseline.
        if controlLoan || operation == "track.set_automation", let pid = runtime.logicProPID(),
           let windows = runtime.onScreenWindowList() {
            let popups = LogicOnScreenWindows.logicOwned(windows, logicPID: pid)
                .filter { $0.layer == LogicOnScreenWindows.popupMenuLevel }.map(\.number)
            if !popups.isEmpty {
                return .error(HonestContract.encodeStateC(error: .unsupportedState,
                    hint: "An existing Logic popup was left alone. The Mixer was not opened.",
                    extras: ["operation": operation, "write_attempted": false, "menu_closed": false,
                             "popup_windows_left_open": popups]))
            }
        }
        let loan = await borrowingTrackMixer(runtime: runtime, matchingSelection: !["track.set_automation", "track.stack"].contains(operation),
                                             controlLoan: controlLoan, loan: controlLoan && TrackRailSession.selection != nil ? ControlSelection.selectionLoan : nil,
                                             isolation: isolation, write: write)
        var facts: [String: Any] = [:]
        if let hidden = loan.hidden { facts["mixer_shown_and_hidden_again"] = hidden }
        if let reason = loan.reason { facts["mixer_show_error"] = reason }
        guard let result = loan.value ?? unavailable?() else {
            facts["operation"] = operation
            facts["write_attempted"] = false
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "The Mixer could not be shown with readable strips.", extras: facts))
        }
        guard var envelope = decodedJSONObject(result.message) else {
            guard !result.isSuccess else { return result }
            facts["operation"] = operation
            return .error(HonestContract.encodeStateC(error: .axWriteFailed, hint: result.message, extras: facts))
        }
        envelope.merge(facts) { _, new in new }
        return result.with(message: HonestContract.jsonString(envelope))
    }

    private static func trackListCovered(runtime: AXLogicProElements.Runtime) -> Bool {
        guard let window = AXLogicProElements.mainWindow(runtime: runtime) else { return false }
        let reading = AXLogicProElements.allTrackHeadersReadWithRail(in: window, runtime: runtime)
        guard case .read(let headers) = reading.read, !headers.isEmpty, let rail = reading.rail,
              let scroll: AXUIElement = AXHelpers.getAttribute(rail, kAXParentAttribute as String, runtime: runtime.ax),
              AXHelpers.getRole(scroll, runtime: runtime.ax) == kAXScrollAreaRole as String,
              let viewport = trackSortFrame(scroll, runtime: runtime, allowZeroHeight: true) else { return false }
        if viewport.isEmpty { return true }
        for header in headers {
            guard !AXHelpers.controlLookupStopped, let frame = trackSortFrame(header, runtime: runtime),
                  viewport.intersection(frame).isEmpty else { return false }
        }
        return true
    }

    // Logic 13 can acknowledge AXPress without moving. Only offer the retained
    // row's own declared action and leave the verdict to verifyTrackSelection.
    static func canPressTrackHeader(_ target: AXUIElement, at index: Int,
                                    runtime: AXLogicProElements.Runtime, sharedChallenge: Bool = false) -> Bool {
        guard runtime.ax.actionNames(target).contains(kAXPressAction as String),
              let window = AXLogicProElements.mainWindow(runtime: runtime) else { return false }
        let reading = AXLogicProElements.allTrackHeadersReadWithRail(in: window, runtime: runtime)
        guard case .read(let rows) = reading.read, rows.indices.contains(index), CFEqual(rows[index], target),
              let rail = reading.rail, case .success(let raw) = AXHelpers.childrenResult(rail, runtime: runtime.ax),
              raw.elementsEqual(rows, by: { CFEqual($0, $1) }),
              let scroll: AXUIElement = AXHelpers.getAttribute(rail, kAXParentAttribute as String, runtime: runtime.ax),
              AXHelpers.getRole(scroll, runtime: runtime.ax) == kAXScrollAreaRole as String,
              let viewport = trackSortFrame(scroll, runtime: runtime),
              let frame = trackSortFrame(target, runtime: runtime), viewport.contains(frame) else { return false }
        let names = rows.compactMap { try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: runtime.ax).get() }
        guard names.count == rows.count, !names[index].isEmpty else { return false }
        let matches = names.filter { $0 == names[index] }.count
        guard (sharedChallenge ? matches > 1 : matches == 1),
              textEditorFocusedRefusal(runtime: runtime, operation: "track selection") == nil,
              let current = AXLogicProElements.findTrackHeader(at: index, runtime: runtime) else { return false }
        return CFEqual(current, target)
    }

    static func defaultSelectTrack(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        processRuntime: ProcessUtils.Runtime = .production
    ) async -> ChannelResult {
        if runtime.usesMixerSelection, TrackRailSession.selection == nil {
            return await TrackRailSession.$selection.withValue(TrackRailSession()) {
                await defaultSelectTrack(params: params, runtime: runtime, processRuntime: processRuntime)
            }
        }
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.select") }
        // Read the focus before anything else touches Logic, as the mute, solo and arm entry point
        // does. Moving the selection ends an open text editor and Logic commits its pending text.
        // Measured on Logic 13.0 (7801), ko-KR, at b024d60c: with Track > Rename Track open on
        // track 2 holding "Pending1600", select index 0 answered State A, the field was gone and
        // track 2 was named "Pending1600", in 3 of 3 trials.
        // During a presentation change Logic can briefly omit AXFocusedUIElement.
        // Classify the next reading before testing for persistent unnamed Tracks focus.
        // It is one reading, however late: on a busy Mac the first alone can take longer than any limit set here.
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.select") }
        var selectionFocus = readLogicKeyboardFocus(runtime: runtime, allowEmptyProjectFocus: runtime.usesMixerSelection)
        if selectionFocus == .unreadable(.focusedElement) {
            guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.select") }
            try? await Task.sleep(for: .milliseconds(20))
            guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.select") }
            if OperationTraceContext.current?.deadline.map({ ContinuousClock.now < $0 }) ?? true {
                selectionFocus = readLogicKeyboardFocus(runtime: runtime, allowEmptyProjectFocus: runtime.usesMixerSelection)
            }
        }
        if let refusal = textEditorFocusedRefusal(runtime: runtime, operation: "track selection",
                                                  sendsNoKey: true, initialFocus: selectionFocus),
           !(refusal.extras["focus_guard"] as? String == kAXTextFieldRole as String
             && leaveUnchangedNameField(runtime: runtime)) {
            guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.select") }
            var hint = refusal.hint
            if refusal.extras["focus_guard"] as? String == "focus_unreadable" {
                let covered = trackListCovered(runtime: runtime)
                hint = "Logic's focused element did not read, so track selection was refused to protect pending text."
                if covered {
                    hint += " The Mixer or an editor covers the track list, so close it or make it smaller."
                }
            }
            return .error(HonestContract.encodeStateC(
                error: refusal.error,
                hint: hint,
                extras: ["requested": index].merging(refusal.extras) { _, new in new }
            ))
        }
        let target = AXHelpers.deadlineSearch { AXLogicProElements.findTrackHeader(at: index, runtime: runtime) }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.select") }
        guard let target else {
            // v3.1.0 (T3) — missing track is a hard failure; no retry will
            // help. Keep legacy error-string path for ChannelResult.error so
            // existing callers that look at .isSuccess still see a failure,
            // but encode the structured envelope.
            var covered = false
            if let window = AXLogicProElements.mainWindow(runtime: runtime) {
                if case .read = AXLogicProElements.allTrackHeadersRead(in: window, runtime: runtime) {} else {
                    covered = UndrawnTrackList.isHiddenByMixer(in: window, runtime: runtime)
                }
            }
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: covered ? UndrawnTrackList.hint : "Track at index \(index) not found",
                extras: ["requested": index]
            ))
        }
        let activation = ActivationWitness()
        let background = ControlSelection.backgroundTrackWrite(runtime)
        if !background, !(await acquireLogicFrontmost(processRuntime: processRuntime, witness: activation)) {
            return .error(HonestContract.encodeStateC(
                error: .logicNotFrontmost,
                hint: "Logic could not be confirmed frontmost before selecting track \(index); nothing was "
                    + "written and the invocation terminated after bounded acquisition.",
                extras: terminalNoHumanExtras(["requested": index, "frontmost_error": "logic_not_frontmost"])
            ))
        }
        if runtime.usesMixerSelection {
            return await trackMixerWrite(operation: "track.select", runtime: runtime, controlLoan: true) {
                guard let selection = ControlSelection.pending ?? ControlSelection.Pairing(runtime, index),
                      selection.index == index, CFEqual(selection.rail.headers[index], target)
                else { return ControlSelection.unreadable(index) }
                if ControlSelection.selectingForRename, let peers = selection.sharedPeers(index) {
                    return selection.shared(peers, target: index)
                }
                let result = selection.select()
                return activation.activated ? mergingInventoryExtras(["frontmost_changed": true], into: result) : result
            }
        }
        var focusWasOnTarget = false
        var writeAttempted = false
        // The reads that prepare the write may reuse the rail their first lookup found
        // (`TrackRailSession`); the custody read in front of each write, every settle poll and the
        // verification below read the rail as discovery finds it now.
        func select() -> AXLogicProElements.TrackSelectionOutcome {
            let outcome = TrackRailSession.scoped {
                AXLogicProElements.selectTrackOutcome(at: index, runtime: runtime, heldHeader: background ? target : nil,
                    permittingWrite: { !AXHelpers.controlLookupStopped }, willWrite: { writeAttempted = true },
                    requireMixer: background || ControlSelection.selectionLoan != nil,
                    onFocusDetour: { focusWasOnTarget = true })
            }
            // The router may return another channel's reply. Preserve each AX
            // decision without recording project, header or strip names.
            Log.info("track_select_ax index=\(index) outcome=\(outcome) write_attempted=\(writeAttempted)", subsystem: "ax")
            return outcome
        }
        var outcome = select()
        if !writeAttempted && AXHelpers.controlLookupStopped { return trackLookupInterrupted("track.select") }
        // Logic 13 moves the selection only through the Mixer. A hidden one is shown for the write and hidden again.
        var mixerHidden: Bool?
        var mixerShowError: Any?
        if outcome == .mixerRefused("mixer_selected_child_not_at_selected_row"),
           await waitForEffect(2, { mixerIsReadable(runtime: runtime) }) {
            outcome = select()
        }
        if outcome == .mixerRefused("mixer_unavailable") {
            let loan = await borrowingTrackMixer(runtime: runtime, selectingTrack: true, loan: ControlSelection.selectionLoan) { select() }
            if let selected = loan.value { outcome = selected }
            mixerHidden = loan.hidden
            mixerShowError = loan.reason
        }
        if outcome == .mixerRefused("mixer_not_in_tracks_view"), !background,
           ControlSelection.selectionLoan == nil, mixerHidden != false,
           canPressTrackHeader(target, at: index, runtime: runtime),
           processRuntime.logicIsFrontmost(), !AXHelpers.controlLookupStopped {
            writeAttempted = true
            _ = AXHelpers.performAction(target, kAXPressAction, runtime: runtime.ax)
            outcome = .acknowledged
        }
        if background || ControlSelection.selectionLoan != nil, case .mixerRefused(let reason) = outcome {
            return .error(HonestContract.encodeStateC(error: .selectionNotExclusive,
                hint: "Could not show a readable Mixer and verify the target strip. The action was not sent.",
                extras: ["requested": index, "mixer_refusal": reason, "write_attempted": writeAttempted]))
        }
        if outcome == .mixerUnsettled {
            // A Mixer strip was written and the requested header did not settle as the only
            // selected row. Whatever row reads selected now, it is not proven to be the requested
            // track, so this is a failure, never a read-back by ordinal.
            return .error(HonestContract.encodeStateC(
                error: .readbackMismatch,
                hint: "The Mixer write for track \(index) did not settle on that track; the selection is not claimed and later channel fallback is blocked.",
                extras: [
                    "requested": index,
                    "reason_detail": "mixer_write_unsettled",
                    "focus_was_on_target": focusWasOnTarget,
                    "write_attempted": true,
                    "fallback_unsafe": true,
                    "safe_to_retry": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
            ))
        }
        guard outcome.permitsReadback else {
            var extras: [String: Any] = ["requested": index]
            if writeAttempted {
                extras.merge([
                    "write_attempted": true,
                    "fallback_unsafe": true,
                    "safe_to_retry": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]) { _, new in new }
            }
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: writeAttempted
                    ? "The AX selection attempt for track \(index) reported failure after a write; whether selection landed is unknown, so later channel fallback is blocked."
                    : "Failed to select track \(index) via the AX selection ladder",
                extras: extras
            ))
        }

        // v3.1.0 (T3) — verifyTrackSelection already retries 6× at 100ms
        // intervals internally (see TrackSelectionVerification). We surface
        // the outcome as a 3-state Honest Contract response rather than the
        // legacy free-form text. Existing `verified:true/false` JSON path
        // stays valid because the new envelope still contains those keys.
        let verification = await verifyTrackSelection(index: index, runtime: runtime, retained: target)
        if AXHelpers.controlLookupStopped {
            guard writeAttempted else { return trackLookupInterrupted("track.select") }
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable,
                extras: ["requested": index, "write_attempted": true, "safe_to_retry": false]))
        }
        var base: [String: Any] = ["requested": index, "selected": index]
        if focusWasOnTarget { base["focus_was_on_target"] = true }
        if case .mixerRefused(let reason) = outcome {
            // The Logic 13 Mixer route wrote nothing: the read-back below is the selection as it was.
            base["mixer_write_attempted"] = false
            base["mixer_refusal"] = reason
        }
        if let mixerHidden { base["mixer_shown_and_hidden_again"] = mixerHidden }
        if let mixerShowError { base["mixer_show_error"] = mixerShowError }
        switch verification {
        case .verified:
            if ControlSelection.selectionLoan != nil {
                guard ReadbackPoll.until(bound: 240_000, step: 8_000, confirm: false, check: {
                    ControlSelection.mixerTargets(index, runtime: runtime) &&
                        ToggleSelection(runtime: runtime).map { rows in
                            rows.headers.indices.contains(index) && CFEqual(rows.headers[index], target)
                                && rows.selected == rows.headers.indices.map { $0 == index }
                        } == true
                }) else {
                    return .error(HonestContract.encodeStateC(error: .selectionNotExclusive,
                        hint: "The Mixer could not be shown or did not confirm the target alone. The action was not sent.",
                        extras: base.merging(["write_attempted": writeAttempted]) { _, new in new }))
                }
            } else if case .mixerRefused = outcome {
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: base))
            }
            return .success(HonestContract.encodeStateA(extras: base.merging([
                "observed": index
            ]) { _, new in new }))
        case .selectionMetadataUnavailable:
            // Ralph-2 / W1 (guardian iter2) — retry budget exhausted: the
            // read-back metadata never surfaced across 6×100ms attempts.
            // Docs (README, CHANGELOG, API.md, PRD) consistently
            // promise `retry_exhausted` for this case; emitting
            // `readback_unavailable` here would make the enum an orphan.
            return .success(HonestContract.encodeStateB(
                reason: .retryExhausted,
                extras: base.merging(["observed": NSNull()]) { _, new in new }
            ))
        case .mismatch(let selectedIndex):
            if let selectedIndex, selectedIndex != index {
                base.removeValue(forKey: "selected")
                base["observed"] = selectedIndex
                base["write_attempted"] = writeAttempted
                base["fallback_unsafe"] = true
                return .error(HonestContract.encodeStateC(error: .readbackMismatch,
                    hint: "Track \(selectedIndex) is selected instead of track \(index).", extras: base))
            }
            return .success(HonestContract.encodeStateB(
                reason: .readbackMismatch,
                extras: base.merging([
                    "observed": selectedIndex as Any? ?? NSNull()
                ]) { _, new in new }
            ))
        case .notExclusive(let alsoSelected, let unreadable):
            // #1097: the target is selected, and other rows are too or did not read. delete and
            // duplicate refuse anything but State A, so they do not act on those rows as well.
            return .success(HonestContract.encodeStateB(
                reason: .readbackMismatch,
                extras: base.merging([
                    "observed": index,
                    "also_selected": alsoSelected,
                    "selection_unreadable": unreadable,
                ]) { _, new in new }
            ))
        case .trackDisappeared:
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Track at index \(index) disappeared during selection verification",
                extras: base
            ))
        }
    }

    static func defaultSetTrackToggle(
        params: [String: String],
        button buttonName: String,
        runtime: AXLogicProElements.Runtime = .production,
        keyRuntime: AXMouseHelper.Runtime = .production,
        processRuntime callerProcessRuntime: ProcessUtils.Runtime = .production,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        let operation = switch buttonName {
        case UIFlow.mute.canonical: "track.set_mute"
        case UIFlow.solo.canonical: "track.set_solo"
        default: "track.set_arm"
        }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
        // #1906: a key-command rung activates Logic when it is not frontmost, which breaks the
        // click-free contract; every activation this toggle makes is counted so the reply says so.
        let activation = ActivationWitness()
        let processRuntime = ProcessUtils.Runtime(
            logicProPID: callerProcessRuntime.logicProPID,
            fallbackLogicProPID: callerProcessRuntime.fallbackLogicProPID,
            logicProRunning: callerProcessRuntime.logicProRunning,
            activateLogicPro: { activation.mark(); return callerProcessRuntime.activateLogicPro() },
            logicIsFrontmost: callerProcessRuntime.logicIsFrontmost,
            logicProBundleURL: callerProcessRuntime.logicProBundleURL
        )
        // Read the focus before anything else touches Logic. Measured on Logic 13 (7801):
        // with the track rename field focused, the field was already gone when the press rung
        // started. Looking up the header's toggle ended the edit and COMMITTED its pending text,
        // and the key rung's focus guard then saw a checkbox and let the key through.
        if let refusal = toggleFocusRefusal(runtime: runtime) {
            guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
            return .error(HonestContract.encodeStateC(
                error: refusal.error,
                hint: refusal.hint,
                extras: [
                    "track": index,
                    "button": buttonName,
                    "requested": (params["enabled"] ?? "true") == "true",
                ].merging(refusal.extras) { _, new in new }
            ))
        }
        let finder: (Int) -> AXUIElement? = switch buttonName {
        case UIFlow.mute.canonical: { AXLogicProElements.findTrackMuteButton(trackIndex: $0, runtime: runtime) }
        case UIFlow.solo.canonical: { AXLogicProElements.findTrackSoloButton(trackIndex: $0, runtime: runtime) }
        case AXLocalePolicy.trackRecordButton.canonical: { AXLogicProElements.findTrackArmButton(trackIndex: $0, runtime: runtime) }
        default: { _ in nil }
        }
        let found = AXHelpers.deadlineSearch { finder(index) }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
        guard let button = found else {
            return .error("Cannot find \(buttonName) button on track \(index)")
        }
        let desired: Bool = (params["enabled"] ?? "true") == "true"
        var baseExtras: [String: Any] = [
            "track": index,
            "button": buttonName,
            "requested": desired,
            "verification_source": "ax_value"
        ]

        // Success is judged ONLY by re-reading this checkbox AXValue (the
        // observed effect), NEVER by an AX action's return code: on real Logic
        // 12.x the track-header M/S/R actions return non-zero even when they
        // no-op (#106 sites-6/7), so trusting the return would fabricate a
        // State A on a control that never moved.
        func readValue() -> Bool? {
            guard let v = AXHelpers.getValue(button, runtime: runtime.ax) else { return nil }
            if let n = v as? NSNumber { return n.boolValue }
            if let b = v as? Bool { return b }
            if let i = v as? Int { return i != 0 }
            if let s = v as? String {
                switch s.lowercased() {
                case "1", "true": return true
                case "0", "false": return false
                default: return nil
                }
            }
            return nil
        }

        // Toggle-from-read: already at the desired state → verified no-op. No
        // rung runs, so no keyboard/coordinate event is ever fired.
        let initial = readValue()
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
        if let current = initial, current == desired {
            return .success(HonestContract.encodeStateA(extras: baseExtras.merging([
                "observed": desired,
                "action": "no-op"
            ]) { _, new in new }))
        }

        func pollMatched(deadlineMs: Int) -> Bool {
            ReadbackPoll.until(bound: UInt32(max(0, deadlineMs)) * 1_000, confirm: false) {
                if let after = readValue(), after == desired { return true }
                return false
            }
        }

        // #106 / ADR-001: coordinate-free per-op actuator ladder. Every rung
        // actuates WITHOUT any mouse/coordinate primitive (the former HID-click
        // last resort is deleted). Live-verified on Logic 12.3: SOLO flips on
        // AXPress; MUTE needs exclusive-select + key 'm'; ARM needs
        // exclusive-select + the configurable "Toggle Track Record Enable" key
        // chord. The read-back — not each rung's return value — decides State A.
        //
        // ARM honesty baseline: capture whether transport is ALREADY recording
        // (nil = UNREADABLE, kept distinct from readable-false) so a mis-assigned
        // arm key that instead triggers transport Record is caught by the guard
        // below, and an unreadable transport can never be coerced to "not
        // recording" under an arm State-A claim (#2).
        let recordingBaselineState: Bool? =
            (buttonName == AXLocalePolicy.trackRecordButton.canonical) ? transportRecordingState(runtime: runtime) : nil

        // The press rung is skipped only where this process and this document were already seen
        // to acknowledge a press of this button and change nothing (`TrackRungMemory`). The key
        // rung it falls to has every gate it always had.
        let rungScope = AXLogicProElements.trackRungScope(runtime: runtime)
        let pressRemembered = TrackRungMemory.Rung.press(buttonName)
        let background = ControlSelection.backgroundTrackWrite(runtime)
        let pressIsInert = !background && runtime.rungMemory.isInert(pressRemembered, in: rungScope)
            && (!ControlSelection.directedToggle || ControlSelection.keyTargets(index, runtime: runtime))

        let posts = KeyPostCounter()
        let countingKeys = posts.counting(keyRuntime)
        var originalSelection: ToggleSelection?
        var selectionWritten = false
        var lastKeyPosting: KeyCommandInputSource.Posting?
        func ladder(includePress: Bool) -> [TrackToggleRung] {
            trackToggleLadder(
                button: button,
                buttonName: buttonName,
                index: index,
                desired: desired,
                readValue: readValue,
                runtime: runtime,
                keyRuntime: countingKeys,
                processRuntime: processRuntime,
                environment: environment,
                includePress: includePress,
                backgroundOnly: background,
                captureSelection: { originalSelection = $0 },
                onSelectionWrite: {
                    selectionWritten = true
                },
                onKeyPosting: { lastKeyPosting = $0 }
            )
        }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
        var outcome = runTrackToggleLadder(
            rungs: ladder(includePress: !pressIsInert),
            desired: desired,
            readValue: readValue,
            pollMatched: { pollMatched(deadlineMs: $0) }
        )
        // What was remembered is an order, not a removal. A key route that refused before any key
        // was posted has written nothing, so the press the original ladder would have tried first
        // is still open, and a press that does work is no longer remembered as inert.
        // A refusal because the focus is a text editor or a modal is the exception: the entry guard
        // refuses to touch the header in that state, and a press would end the edit. That guard is
        // run again directly in front of the press, because the refusal that got here may have come
        // before the focus was read, and the control must still lie in the track's row. No
        // selection write and no key post may have been made in this call.
        if pressIsInert, case .refused(let refusal) = outcome, posts.count == 0,
           !selectionWritten, refusal.error != .unsafeFocusForSyntheticKey,
           refusal.extras["fallback_unsafe"] as? Bool != true,
           textEditorFocusedRefusal(runtime: runtime) == nil,
           !AXLogicProElements.dialogPresent(runtime: runtime),
           AXLogicProElements.findTrackHeader(at: index, runtime: runtime).map({
               AXLogicProElements.isElement(button, within: $0, runtime: runtime)
           }) ?? false {
            let pressOnly = runTrackToggleLadder(
                rungs: Array(ladder(includePress: true).prefix(1)),
                desired: desired,
                readValue: readValue,
                pollMatched: { pollMatched(deadlineMs: $0) }
            )
            if case .landed = pressOnly {
                runtime.rungMemory.forget(pressRemembered)
                outcome = pressOnly
            }
        }

        // Restore before handling any outcome, including a refused or exhausted key.
        let selectionRestored = !selectionWritten || originalSelection?.restore(
            afterSelecting: index, runtime: runtime, processRuntime: processRuntime) == true
        if selectionWritten { baseExtras["write_attempted"] = true }
        if !selectionRestored {
            baseExtras["selection_restored"] = false
            baseExtras["fallback_unsafe"] = true
        }

        // A key posted after a press whose whole poll window passed without a change is the
        // observation that the press does nothing here. The ladder reads the value before every
        // post, so a press that published late would have ended it as the press's own landing.
        switch outcome {
        case .landed(let action) where !pressIsInert && action.hasPrefix("keyboard"):
            runtime.rungMemory.recordInert(pressRemembered, in: rungScope)
        case .exhausted where pressIsInert:
            // The key alone did not deliver: probe from the full ladder again next time.
            runtime.rungMemory.forget(pressRemembered)
        default:
            break
        }

        switch outcome {
        case .refused(let refusal):
            let keysPosted = posts.count
            guard keysPosted > 0 else {
                // A refused rung posted NO key, so our action caused no transport
                // side effect — return the distinct fail-closed reason directly.
                return .error(HonestContract.encodeStateC(
                    error: refusal.error,
                    hint: refusal.hint,
                    // A refusal describes the key rung. It cannot undo a prior selection write.
                    extras: refusal.extras.merging(baseExtras) { _, actual in actual }
                ))
            }
            // A retry was refused after a key had been posted: the control may have changed, and for
            // arm the key may have started transport recording instead. The reply says so and
            // carries the post history; it does not claim that no key was posted.
            if buttonName == AXLocalePolicy.trackRecordButton.canonical,
               let post = transportRecordingState(runtime: runtime),
               post, recordingBaselineState != true {
                return .error(HonestContract.encodeStateC(
                    error: .axWriteFailed,
                    hint: armRecordingStartedHint(index: index),
                    extras: baseExtras.merging(terminalNoHumanExtras([
                        "recording_started": true,
                        "keys_posted": keysPosted,
                        "write_attempted": true,
                    ])) { _, new in new }
                ))
            }
            return .error(HonestContract.encodeStateC(
                error: refusal.error,
                hint: "\(keysPosted) key post(s) were made before this refusal, so the control may have "
                    + "changed and was not read back to the requested value. The refusal that ended the "
                    + "retry: \(refusal.hint)",
                extras: baseExtras.merging(refusal.extras) { _, new in new }
                    .merging(["keys_posted": keysPosted, "write_attempted": true]) { _, new in new }
            ))

        case .landed(let action):
            // ARM honesty guard — only when we would otherwise claim State A.
            if buttonName == AXLocalePolicy.trackRecordButton.canonical {
                // One whole-window read can fail while Logic redraws (seen with the Browser just opened), so
                // it is read again for a moment; it changes nothing in Logic.
                var recording: Bool?
                _ = ReadbackPoll.until(bound: 1_000_000, step: 100_000, confirm: false) {
                    recording = transportRecordingState(runtime: runtime)
                    return recording != nil
                }
                guard let post = recording else {
                    // Transport Record UNREADABLE post-actuate: we cannot prove the
                    // arm key did not instead start transport recording, so never
                    // claim a clean arm (#2). Fail closed, distinct from State A.
                    return .error(HonestContract.encodeStateC(
                        error: .transportStateUnknown,
                        hint: armTransportUnknownHint(index: index),
                        extras: baseExtras.merging(terminalNoHumanExtras([
                            "transport_state": "unknown"
                        ])) { _, new in new }
                    ))
                }
                if post, recordingBaselineState != true {
                    // A mis-assigned key started transport Record instead of
                    // record-enable — fail closed even if the checkbox reads armed.
                    return .error(HonestContract.encodeStateC(
                        error: .axWriteFailed,
                        hint: armRecordingStartedHint(index: index),
                        extras: baseExtras.merging(terminalNoHumanExtras([
                            "recording_started": true
                        ])) { _, new in new }
                    ))
                }
                if recordingBaselineState == true, !post {
                    return .error(HonestContract.encodeStateC(
                        error: .readbackMismatch,
                        hint: armRecordingStoppedHint(index: index),
                        extras: baseExtras.merging(terminalNoHumanExtras([
                            "recording_stopped": true
                        ])) { _, new in new }
                    ))
                }
            }
            // A selection setter can itself change the control. Only the retained control's
            // final value, after all cleanup, can verify the requested effect.
            // Always read it: one matching poll sample is not the settled value (a lagging second
            // toggle can still land), so the value is read again after a short settle.
            keyRuntime.sleepMicros(syntheticKeyRetrySettleMicros)
            let finalValue = readValue()
            baseExtras["action"] = action
            baseExtras["observed"] = finalValue.map { $0 as Any } ?? NSNull()
            baseExtras.merge(restoreFailedExtras(lastKeyPosting)) { _, new in new }
            guard selectionRestored, finalValue == desired else {
                return .success(HonestContract.encodeStateB(
                    reason: finalValue == nil ? .readbackUnavailable : .readbackMismatch, extras: baseExtras))
            }
            // A key command acts only with Logic frontmost; that route activated Logic, so the
            // value is right but the request was not click-free: never State A.
            if action.hasPrefix("keyboard-") {
                baseExtras["route"] = "keyboard_key_command"
            }
            if action.hasPrefix("keyboard-"), activation.activated {
                baseExtras["frontmost_changed"] = true
                return .success(HonestContract.encodeStateB(reason: .frontmostChanged, extras: baseExtras))
            }
            return .success(HonestContract.encodeStateA(extras: baseExtras))

        case .exhausted:
            // Even a FAILED arm may have started transport Record via a
            // mis-assigned key — surface that distinctly when it is readable.
            if buttonName == AXLocalePolicy.trackRecordButton.canonical,
               let post = transportRecordingState(runtime: runtime),
               post, recordingBaselineState != true {
                return .error(HonestContract.encodeStateC(
                    error: .axWriteFailed,
                    hint: armRecordingStartedHint(index: index),
                    extras: baseExtras.merging(terminalNoHumanExtras([
                        "recording_started": true
                    ])) { _, new in new }
                ))
            }
            if background {
                baseExtras["write_attempted"] = true
                baseExtras["safe_to_retry"] = false
                baseExtras["action"] = "press"
                baseExtras["observed"] = readValue().map { $0 as Any } ?? NSNull()
                baseExtras["hint"] = "The directed press did not settle. No keyboard shortcut was sent."
                return .error(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: baseExtras))
            }
            // Fail closed — NEVER a coordinate fallback.
            let source = keyRuntime.inputSource.currentInputSource()
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: trackToggleFailHint(buttonName: buttonName, index: index, desired: desired,
                                          keysPosted: posts.count, posting: lastKeyPosting, source: source),
                extras: baseExtras.merging(terminalNoHumanExtras(
                    keyCommandExtras(keysPosted: posts.count, posting: lastKeyPosting, source: source)
                )) { _, new in new }
            ))
        }
    }

    // Keep the unfiltered rail. A missing role must not silently drop a selected peer.
    struct ToggleSelection: @unchecked Sendable {
        let rail: AXUIElement
        let headers: [AXUIElement]
        let selected: [Bool]

        init?(on discovered: AXUIElement? = nil, runtime: AXLogicProElements.Runtime) {
            guard let rail = discovered ?? TrackRailSession.fresh({ AXLogicProElements.getTrackHeaders(runtime: runtime) }),
                  case .success(let rows) = AXHelpers.childrenResult(rail, runtime: runtime.ax),
                  !rows.isEmpty else { return nil }
            var states: [Bool] = []
            for row in rows {
                if TrackRailSession.selection != nil, runtime.ax.attributeValuesResult != nil {
                    let values = AXHelpers.getNonHelpAttributes(row,
                        [kAXRoleAttribute, kAXSelectedAttribute, kAXDescriptionAttribute] as [String],
                        runtime: runtime.ax, permittingRead: { !AXHelpers.walkStopped })
                    guard case .success(let role as String) = values[0], role == kAXLayoutItemRole as String,
                          case .success(let value) = values[1], let state = AXValueExtractors.selectedState(value)
                    else { return nil }
                    states.append(state)
                    continue
                }
                guard AXHelpers.getRole(row, runtime: runtime.ax) == (kAXLayoutItemRole as String),
                      let state = AXValueExtractors.extractSelectedState(row, runtime: runtime.ax)
                else { return nil }
                states.append(state)
            }
            self.rail = rail
            headers = rows
            selected = states
        }

        func current(on discovered: AXUIElement? = nil, runtime: AXLogicProElements.Runtime) -> [Bool]? {
            guard let live = ToggleSelection(on: discovered, runtime: runtime), CFEqual(rail, live.rail),
                  headers.elementsEqual(live.headers, by: { CFEqual($0, $1) }) else { return nil }
            return live.selected
        }

        private func permits(_ expected: [Bool], on discovered: AXUIElement? = nil,
                     runtime: AXLogicProElements.Runtime, processRuntime: ProcessUtils.Runtime) -> Bool {
            current(on: discovered, runtime: runtime) == expected
                && syntheticKeyFocusRefusal(runtime: runtime) == nil && processRuntime.logicIsFrontmost()
        }

        func guardWrite(at index: Int, expecting states: [Bool], runtime: AXLogicProElements.Runtime,
                        processRuntime: ProcessUtils.Runtime) -> AXLogicProElements.SelectionWriteGuard {
            { rail, row in
                guard CFEqual(row, headers[index]) else { return false }
                return permits(states, on: rail, runtime: runtime, processRuntime: processRuntime)
            }
        }

        func restore(afterSelecting target: Int, runtime: AXLogicProElements.Runtime,
                     processRuntime: ProcessUtils.Runtime) -> Bool {
            if current(runtime: runtime) == selected { return true }
            let temporary = headers.indices.map { $0 == target }
            let original = selected.indices.filter { selected[$0] }
            func settled() -> Bool {
                ReadbackPoll.until(bound: 240_000, step: 8_000, confirm: false) {
                    current(runtime: runtime) == selected
                }
            }
            guard permits(temporary, runtime: runtime, processRuntime: processRuntime) else { return false }
            if original.count == 1, let index = original.first {
                let outcome = AXLogicProElements.selectTrackOutcome(
                    at: index, runtime: runtime,
                    validateSelection: guardWrite(at: index, expecting: temporary, runtime: runtime,
                                                  processRuntime: processRuntime))
                guard outcome.permitsReadback else { return false }
                // Targeting needs the rail. Restoration also owes the original
                // visible Mixer membership, which can follow the rail later.
                guard let origin = ControlSelection.toggleOrigin, origin.mixer != nil else { return settled() }
                return ReadbackPoll.until(bound: 240_000, step: 8_000, confirm: false) {
                    origin.sameRows(checkSelection: true)
                }
            }
            let rows = original.map { headers[$0] }
            _ = AXHelpers.setAttribute(rail, kAXSelectedChildrenAttribute, rows as CFArray, runtime: runtime.ax)
            if settled() { return true }

            // Recover an ignored bulk setter only from the exact selection we left behind.
            // Each row must produce the expected intermediate selection before another write.
            var expected = temporary
            for index in headers.indices where expected[index] != selected[index] {
                guard permits(expected, runtime: runtime, processRuntime: processRuntime) else { return false }
                _ = AXHelpers.setAttribute(headers[index], kAXSelectedAttribute,
                    selected[index] ? kCFBooleanTrue : kCFBooleanFalse, runtime: runtime.ax)
                expected[index] = selected[index]
                if current(runtime: runtime) == selected { return true }
            }
            return settled()
        }
    }

    // MARK: - Ladder runner (#3 double-toggle halt barrier)

    enum RungOutcome {
        case actuated
        case alreadyLanded
        case landed
        case refused(RungRefusal)
        case exhausted
    }

    /// A fail-closed refusal from a rung: a distinct Honest-Contract error, an
    /// operator-facing hint, and structured extras merged into the State C body.
    struct RungRefusal {
        let error: HonestContract.FailureError
        let hint: String
        let extras: [String: Any]
    }

    private static func terminalNoHumanExtras(
        _ extras: [String: Any] = [:]
    ) -> [String: Any] {
        extras.merging([
            "terminal": true,
            "terminal_scope": "mcp_request_only",
            "human_intervention_required": false,
            "human_intervention_requests": 0,
            "human_dependent_transitions": 0,
        ]) { _, terminalValue in terminalValue }
    }

    /// Terminal result of running the actuator ladder.
    enum LadderOutcome {
        case landed(action: String)
        case refused(RungRefusal)
        case exhausted
    }

    /// Run the actuator ladder with a HALT BARRIER between rungs (#3). Every rung
    /// is a TOGGLE, not a set: if an earlier rung actually flipped the control but
    /// its AXValue published only AFTER that rung's poll window closed, firing the
    /// next toggle rung would flip it straight BACK. So BEFORE actuating each rung
    /// (which includes re-reading after a prior rung's poll failed) we re-read the
    /// live value; if it ALREADY equals `desired`, we STOP and report State A
    /// attributed to the rung that actually moved it — never actuating again.
    /// `readValue` / `pollMatched` are injected so the barrier is unit-testable
    /// without live timing.
    static func runTrackToggleLadder(
        rungs: [TrackToggleRung],
        desired: Bool,
        readValue: () -> Bool?,
        pollMatched: (Int) -> Bool
    ) -> LadderOutcome {
        var lastActuated: String?
        for rung in rungs {
            // #3 halt barrier — re-read before EVERY actuation.
            if let current = readValue(), current == desired {
                return .landed(action: lastActuated ?? rung.name)
            }
            switch rung.actuate(pollMatched) {
            case .refused(let refusal):
                return .refused(refusal)
            case .alreadyLanded:
                return .landed(action: lastActuated ?? rung.name)
            case .landed:
                return .landed(action: rung.name)
            case .exhausted:
                return .exhausted
            case .actuated:
                lastActuated = rung.name
                if pollMatched(rung.pollMs) {
                    return .landed(action: rung.name)
                }
            }
        }
        return .exhausted
    }

    // MARK: - Coordinate-free track-toggle actuator (#106 / ADR-001)

    /// `kVK_ANSI_M` (46) — Logic's default "Mute selected tracks" key command.
    /// With the target track exclusively selected, pressing it flips that
    /// track-header Mute checkbox (live-verified on Logic 12.3); AXPress on the
    /// checkbox itself is a no-op.
    static let trackMuteKeyCode: CGKeyCode = LayoutKeyResolver.usKeyCodes["m"]!  // U.S. position; posted at the current layout's key

    /// `kVK_ANSI_S` (1) — Logic's default "Solo selected tracks" key command.
    /// AXPress on the track-header Solo checkbox is a live no-op on Logic 12.3.
    static let trackSoloKeyCode: CGKeyCode = LayoutKeyResolver.usKeyCodes["s"]!  // U.S. position; posted at the current layout's key

    /// Frontmost and key-window conditions are polled this far apart and accepted on this many
    /// consecutive positive reads. The bounds below are the fixed waits these polls replaced.
    static let logicFrontmostPollIntervalMicros: useconds_t = 10_000
    static let logicFrontmostStabilityPollCount = 2
    static let logicFrontmostStabilityTimeoutMicros: useconds_t = 2_000_000
    static let logicKeyWindowSettleMicros: useconds_t = 800_000
    /// Polls until Logic's key window and keyboard focus are readable and safe, bounded by
    /// `logicKeyWindowSettleMicros`. The condition is: Logic frontmost, an `AXFocusedWindow`
    /// present, and the focused element reading as no text editor, on two consecutive polls.
    /// Returns whether it was observed. It never decides whether a key may be posted: a false
    /// return only means the bound was spent, and the caller's own gates (exclusive selection,
    /// frontmost, `syntheticKeyFocusRefusal`) still run, so every refusal is unchanged.
    @discardableResult
    static func awaitLogicKeyWindowReady(
        runtime: AXLogicProElements.Runtime,
        processRuntime: ProcessUtils.Runtime,
        sleepMicros: (useconds_t) -> Void
    ) -> Bool {
        func ready() -> Bool {
            guard processRuntime.logicIsFrontmost(),
                  let app = AXLogicProElements.appRoot(runtime: runtime),
                  let _: AXUIElement = AXHelpers.getAttribute(
                    app, kAXFocusedWindowAttribute, runtime: runtime.ax)
            else { return false }
            return readLogicKeyboardFocus(runtime: runtime).readsAsNoEditor
        }
        var consecutive = 0
        var elapsed: useconds_t = 0
        while true {
            consecutive = ready() ? consecutive + 1 : 0
            if consecutive >= logicFrontmostStabilityPollCount { return true }
            if elapsed >= logicKeyWindowSettleMicros { return false }
            sleepMicros(logicFrontmostPollIntervalMicros)
            elapsed += logicFrontmostPollIntervalMicros
        }
    }

    /// Async twin used before an AX selection: polls frontmost on two consecutive reads, bounded
    /// by `bound`. A Logic already in front costs two reads and one poll step.
    /// Bounded acquisition of the foreground before a selection write: two consecutive positive
    /// reads, one poll step apart. The first negative read activates Logic, once; a Logic that
    /// answers true and then false is activated at that point. Returns false when the bound passes
    /// without two stable reads.
    static func acquireLogicFrontmost(
        processRuntime: ProcessUtils.Runtime, witness: ActivationWitness? = nil,
        bound: Duration = .seconds(2),
        step: Duration = .milliseconds(10)
    ) async -> Bool {
        var activated = false
        var consecutive = 0
        var elapsed: Duration = .zero
        while true {
            let frontmost = processRuntime.logicIsFrontmost()
            if !frontmost, !activated {
                witness?.mark()
                activated = true
                _ = processRuntime.activateLogicPro()
            }
            consecutive = frontmost ? consecutive + 1 : 0
            if consecutive >= logicFrontmostStabilityPollCount { return true }
            if elapsed >= bound { return false }
            try? await Task.sleep(for: step)
            elapsed += step
        }
    }

    static func awaitLogicFrontmost(
        processRuntime: ProcessUtils.Runtime,
        bound: Duration = .milliseconds(150),
        step: Duration = .milliseconds(10)
    ) async -> Bool {
        var consecutive = 0
        var elapsed: Duration = .zero
        while true {
            consecutive = processRuntime.logicIsFrontmost() ? consecutive + 1 : 0
            if consecutive >= logicFrontmostStabilityPollCount { return true }
            if elapsed >= bound { return false }
            try? await Task.sleep(for: step)
            elapsed += step
        }
    }

    static let syntheticKeyRetryAttempts = 3
    // #1906 live (LB-20): mute/arm read back ~2 s after the key. A shorter window re-posted a
    // toggle that was still landing, so two toggles cancelled out (arm=false left armed).
    static let syntheticKeyRetryPollMs = 2_500
    static let syntheticKeyRetrySettleMicros: useconds_t = 200_000

    /// `kVK_ANSI_R` (15) — bare 'r' IS transport Record. NEVER post it for arm
    /// (it would start recording instead of toggling record-enable).
    static let transportRecordKeyCode: CGKeyCode = LayoutKeyResolver.usKeyCodes["r"]!  // U.S. position; posted at the current layout's key

    /// Default key CHORD for the record-ARM key command: Ctrl+Shift+E
    /// (`kVK_ANSI_E` (14) + control + shift). Live-confirmed target: Logic's
    /// "Toggle Track Record Enable" command, which toggles record-enable on the
    /// SELECTED track (distinct from transport Record). `setup_arm_key` assigns this chord; `tracks.arm`
    /// posts whatever Logic's own table has assigned (`ArmKeyAssignment`) unless
    /// `LOGIC_PRO_MCP_ARM_KEYCODE` / `LOGIC_PRO_MCP_ARM_KEY_MODIFIERS` name a chord.
    static let defaultArmKeyCode: CGKeyCode = LayoutKeyResolver.usKeyCodes["e"]!  // U.S. position; posted at the current layout's key
    static let defaultArmModifiers: CGEventFlags = [.maskControl, .maskShift]

    /// Environment override keys for the record-arm chord.
    static let armKeyCodeEnvVar = "LOGIC_PRO_MCP_ARM_KEYCODE"
    static let armKeyModifiersEnvVar = "LOGIC_PRO_MCP_ARM_KEY_MODIFIERS"

    /// Outcome of resolving the record-arm key chord from the environment. A
    /// PRESENT-but-unparseable override is a CONFIGURATION ERROR — surfaced so the
    /// arm path fails closed with `arm_key_config_invalid` instead of silently
    /// falling back to the default chord or dropping unknown modifier tokens (#7).
    /// An ABSENT override still uses the built-in default.
    enum ArmChordResolution: Equatable {
        case resolved(code: CGKeyCode, flags: CGEventFlags)
        case invalidKeyCode(String)
        case invalidModifierToken(String)
    }

    /// Resolve the record-arm chord. `LOGIC_PRO_MCP_ARM_KEYCODE` (decimal virtual
    /// keycode) and `LOGIC_PRO_MCP_ARM_KEY_MODIFIERS` (comma list of
    /// control/shift/option/command) override the Ctrl+Shift+E default:
    ///   - ABSENT var → the built-in default (correct, silent).
    ///   - present + valid → parsed value.
    ///   - present keycode that does not parse → `.invalidKeyCode` (NO silent
    ///     fallback to 14).
    ///   - present modifiers with an unknown token → `.invalidModifierToken` (NO
    ///     silently dropped token).
    ///   - present-but-EMPTY modifiers → `.resolved` with no flags (a bare key),
    ///     which the arm path then refuses as unsafe.
    /// Injectable environment for deterministic tests.
    static func resolveArmChord(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ArmChordResolution {
        let code: CGKeyCode
        if let raw = environment[armKeyCodeEnvVar] {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard let parsed = UInt16(trimmed) else { return .invalidKeyCode(trimmed) }
            code = CGKeyCode(parsed)
        } else {
            code = defaultArmKeyCode
        }

        let flags: CGEventFlags
        if let raw = environment[armKeyModifiersEnvVar] {
            var parsed: CGEventFlags = []
            for token in raw.split(separator: ",") {
                let name = token.trimmingCharacters(in: .whitespaces).lowercased()
                if name.isEmpty { continue }
                switch name {
                case "control", "ctrl": parsed.insert(.maskControl)
                case "shift": parsed.insert(.maskShift)
                case "option", "opt", "alt": parsed.insert(.maskAlternate)
                case "command", "cmd": parsed.insert(.maskCommand)
                default: return .invalidModifierToken(name)
                }
            }
            flags = parsed
        } else {
            flags = defaultArmModifiers
        }
        return .resolved(code: code, flags: flags)
    }

    /// The chord `setup_arm_key` works with: a key that is assigned already and that `tracks.arm` posts is checked and
    /// kept, so that no second one is assigned; otherwise the configured chord.
    static func armChordForSetup(
        _ assignment: ArmKeyAssignment, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ArmChordResolution {
        if case let .chord(code, flags) = assignment, !armChordModifiersAreUnsafe(flags),
           environment[armKeyCodeEnvVar] == nil, environment[armKeyModifiersEnvVar] == nil {
            return .resolved(code: code, flags: flags)
        }
        return resolveArmChord(environment: environment)
    }

    /// Single source of truth for arm-chord modifier validity: a bare key (no
    /// modifiers) is unsafe as an arm chord — bare 'r' IS transport Record and any
    /// bare key triggers a global command. Both the runtime arm actuator and the
    /// consent-based key-command auto-setup (#413) refuse such a chord.
    static func armChordModifiersAreUnsafe(_ flags: CGEventFlags) -> Bool {
        flags.isEmpty
    }

    /// Read whether Logic's transport is currently RECORDING (control-bar Record
    /// checkbox), returning nil when it is UNREADABLE. The arm honesty guard MUST
    /// keep nil DISTINCT from a readable `false`: coercing nil→false would let an
    /// unreadable transport masquerade as "not recording" under a State-A arm
    /// claim (#2).
    static func transportRecordingState(runtime: AXLogicProElements.Runtime) -> Bool? {
        AXLogicProElements.readControlBarCheckboxValue(
            matching: AXLocalePolicy.transportRecordControl, runtime: runtime
        )
    }

    /// Ground-truth verification for the arm-key auto-setup (#413): drive a real
    /// record-arm on track 0 through ONLY the given key chord and report whether
    /// record-enable actually flipped — then restore the arm state, the prior
    /// track selection, and the transport recording state, verifying each restore
    /// by read-back.
    ///
    /// The actuation is pinned to the CGEvent key chord alone — never AXPress and
    /// never the fallback toggle ladder. This is load-bearing: the ladder's other
    /// rungs (and a live control surface such as a virtual MCU port) can move
    /// record-enable WITHOUT the key command, which would let the verify pass on a
    /// host where the chord is unmapped and report a false "already configured".
    /// A flip observed here therefore proves the key command specifically is bound
    /// to the record-arm command. The typed result separates a cleanly UNMAPPED
    /// chord (no flip, nothing left mutated — safe to proceed to GUI assignment)
    /// from a PARTIAL restore (a flip or restore failed, host left dirty — must
    /// fail closed), a POST failure, and an unavailable environment, so a partially
    /// mutated host never receives further mutations.
    /// Functional arm-chord verification: flip record-enable with ONLY the chord,
    /// then restore it with the SAME chord, observing both transitions by AX
    /// read-back.
    ///
    /// #415 verify-causality: `.verified` requires TWO opposite chord-correlated
    /// transitions — the flip leg AND the restore leg — each gated by an
    /// arm-not-yet-at-target read immediately before a SUCCESSFUL post (see
    /// `postArmChordAndObserveFlip`). The restore leg IS the "second confirming
    /// flip" #415 asked to consider: a SINGLE external record-enable change
    /// landing inside one observation window (or a settle gap) can at most
    /// satisfy one leg, so with an unmapped chord it degrades to
    /// `.partialRestore` (fail-closed — never GUI assignment, never a false
    /// `.verified`); before any post it is never credited at all. The residual
    /// is DOUBLE external interference — two opposite flips, each landing inside
    /// its own ≤3×600ms window, mimicking both legs — which is observationally
    /// indistinguishable from the chord by AX read-back and is accepted as
    /// irreducible for this surface (a stricter single-attempt window would not
    /// remove it and costs live reliability against slow CGEvent delivery).
    static func armSetupVerify(
        keyCode: CGKeyCode,
        modifiers: CGEventFlags,
        runtime: AXLogicProElements.Runtime = .production,
        keyRuntime: AXMouseHelper.Runtime = .production,
        processRuntime: ProcessUtils.Runtime = .production,
        // Once the command deadline fires this returns true; no verification chord
        // (flip or restore) is posted after it (#413).
        isCancelled: @Sendable () -> Bool = { false }
    ) -> ArmKeyCommandSetup.VerifyResult {
        // No verification chord after the deadline — post ZERO keys.
        if isCancelled() { return .couldNotPost }
        guard let priorTransport = transportRecordingState(runtime: runtime) else { return .environmentUnavailable }
        guard let priorSelection = ToggleSelection(runtime: runtime) else { return .environmentUnavailable }
        guard let armButton = AXLogicProElements.findTrackArmButton(trackIndex: 0, runtime: runtime),
              let curNum = AXHelpers.getValue(armButton, runtime: runtime.ax) as? NSNumber else {
            return .environmentUnavailable
        }
        let current = curNum.intValue != 0

        // Chord-ONLY flip to the opposite arm state.
        let flip = postArmChordAndObserveFlip(
            armButton: armButton, expected: !current,
            keyCode: keyCode, modifiers: modifiers,
            runtime: runtime, keyRuntime: keyRuntime, processRuntime: processRuntime,
            isCancelled: isCancelled
        )

        // If the chord flipped arm, restore it via the SAME chord and confirm.
        var armRestoreFailed = false
        if flip == .flipped {
            if isCancelled() {
                // The deadline fired after the flip — do NOT post a restore chord
                // (no new key after the deadline). Arm is left flipped; report it
                // honestly as a partial restore rather than claiming success.
                armRestoreFailed = true
            } else {
                armRestoreFailed = postArmChordAndObserveFlip(
                    armButton: armButton, expected: current,
                    keyCode: keyCode, modifiers: modifiers,
                    runtime: runtime, keyRuntime: keyRuntime, processRuntime: processRuntime,
                    isCancelled: isCancelled
                ) != .flipped
            }
        }

        // Restore the user's prior track selection (the drive exclusive-selected
        // track 0) and the transport recording state — AX-only, posts no key.
        ControlSelection.regions?.capture(runtime)
        let selectionRestored = priorSelection.restore(afterSelecting: 0, runtime: runtime, processRuntime: processRuntime)
        let transportRestored = restoreTransportRecordingState(priorTransport, runtime: runtime)

        switch flip {
        case .flipped:
            if armRestoreFailed {
                return .partialRestore(detail: "record-enable was flipped to test the chord but could not be restored")
            }
            if !selectionRestored { return .partialRestore(detail: "the prior track selection could not be restored") }
            if !transportRestored { return .partialRestore(detail: "the transport recording state could not be restored") }
            return .verified
        case .postedNoFlip:
            // Nothing on the arm moved (unmapped), but the selection/transport the
            // drive touched must restore — otherwise the host is left dirty.
            if !selectionRestored { return .partialRestore(detail: "the prior track selection could not be restored") }
            if !transportRestored { return .partialRestore(detail: "the transport recording state could not be restored") }
            return .unmapped
        case .couldNotPost:
            if !selectionRestored { return .partialRestore(detail: "the prior track selection could not be restored") }
            if !transportRestored { return .partialRestore(detail: "the transport recording state could not be restored") }
            return .couldNotPost
        }
    }

    /// Exclusive-select track 0, confirm a safe keyboard focus, then post ONLY the
    /// CGEvent key chord (no AXPress, no other rung) and observe the arm read-back
    /// reach `expected`. The selection/focus gates are AX-only and observational,
    /// so they post no key and cannot themselves move arm — the only actuation is
    /// the chord, which is what makes an observed flip prove the key command.
    ///
    /// Success requires a CHORD-CAUSED transition: arm must read NOT-yet-`expected`
    /// immediately before a SUCCESSFUL post, then reach `expected` after it. An arm
    /// already at `expected` before any post is never credited — otherwise an
    /// external flip (a live control surface, another agent) could fabricate a pass
    /// for an unmapped chord. Only a post whose `postFlaggedKeyEvent` returned true
    /// enables the late-published double-toggle credit, so a FAILED post plus an
    /// external transition is never mistaken for chord causality. The result
    /// distinguishes a flip, a posted-but-no-flip (unmapped), and a could-not-post.
    private enum ChordFlipResult { case flipped, postedNoFlip, couldNotPost }

    private static func postArmChordAndObserveFlip(
        armButton: AXUIElement,
        expected: Bool,
        keyCode: CGKeyCode,
        modifiers: CGEventFlags,
        runtime: AXLogicProElements.Runtime,
        keyRuntime: AXMouseHelper.Runtime,
        processRuntime: ProcessUtils.Runtime,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> ChordFlipResult {
        func armValue() -> Bool? {
            (AXHelpers.getValue(armButton, runtime: runtime.ax) as? NSNumber)?.boolValue
        }
        // No chord after the command deadline — post ZERO keys.
        if isCancelled() { return .couldNotPost }
        // The arm key command acts on the SELECTED track: exclusively select track
        // 0 and prove Logic is stably frontmost before any post.
        if confirmExclusiveSelectionRefusal(
            index: 0, runtime: runtime, processRuntime: processRuntime,
            sleepMicros: keyRuntime.sleepMicros
        ) != nil { return .couldNotPost }

        var anyPosted = false
        for attempt in 0..<syntheticKeyRetryAttempts {
            // Double-toggle guard: a SUCCESSFUL post THIS call already happened and
            // its flip published late — credit it without re-posting.
            if anyPosted, armValue() == expected { return .flipped }
            // IME-03: the chord goes out exactly as tracks.arm sends it, through the shared layout
            // switch, and every check below is read inside it, directly in front of the post.
            enum Leg { case stop, lateFlip, posted(Bool) }
            let outcome = keyRuntime.inputSource.withKeyCommandLayout(
                keyCode: keyCode, flags: modifiers, includeControlChords: true,
                settleAfter: { if case .posted(true) = $0 { return true } else { return false } }, {
                () -> Leg in
                // A flip of an earlier post that published during the wait is credited, never re-posted.
                if anyPosted, armValue() == expected { return .lateFlip }
                guard processRuntime.logicIsFrontmost(),
                      selectionIsExclusive(index: 0, runtime: runtime) else { return .stop }
                if syntheticKeyFocusRefusal(runtime: runtime) != nil { return .stop }
                // Causality: arm must be NOT-yet-`expected` right before the post, so an
                // arm already at `expected` (an external flip) is never chord-credited.
                guard armValue() != expected else { return .stop }
                // No new key after the deadline (checkpoint immediately before the post).
                if isCancelled() { return .stop }
                // Only a SUCCESSFUL post can be credited for a subsequent transition.
                return .posted(keyRuntime.postFlaggedKeyEvent(keyCode, modifiers))
            })
            let posted: Bool
            switch outcome {
            case .refused:
                return anyPosted ? .postedNoFlip : .couldNotPost
            case let .posted(leg, posting):
                // A source that did not come back ends the verification: nothing more is posted.
                if case let .switched(_, _, restore) = posting, !restore.restored {
                    if case .lateFlip = leg { return .flipped }
                    if case .posted(true) = leg {
                        return ReadbackPoll.until(bound: UInt32(syntheticKeyRetryPollMs) * 1_000, confirm: false,
                                                  check: { armValue() == expected }) ? .flipped : .postedNoFlip
                    }
                    return anyPosted ? .postedNoFlip : .couldNotPost
                }
                if case .lateFlip = leg { return .flipped }
                guard case let .posted(sent) = leg else { return anyPosted ? .postedNoFlip : .couldNotPost }
                posted = sent
            }
            anyPosted = anyPosted || posted
            guard posted else {
                if attempt < syntheticKeyRetryAttempts - 1 {
                    keyRuntime.sleepMicros(syntheticKeyRetrySettleMicros)
                    continue
                }
                return anyPosted ? .postedNoFlip : .couldNotPost
            }
            // transition observed after the post
            if ReadbackPoll.until(bound: UInt32(syntheticKeyRetryPollMs) * 1_000, confirm: false, check: { armValue() == expected }) {
                return .flipped
            }
            if attempt < syntheticKeyRetryAttempts - 1 {
                keyRuntime.sleepMicros(syntheticKeyRetrySettleMicros)
            }
        }
        return anyPosted ? .postedNoFlip : .couldNotPost
    }

    /// Restore Logic's transport recording state to `prior`, verifying by
    /// read-back. Used by `armSetupVerify` so a mis-assigned arm chord that instead
    /// toggled transport Record can never be left recording.
    private static func restoreTransportRecordingState(
        _ prior: Bool,
        runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard let current = transportRecordingState(runtime: runtime) else { return false }
        if current != prior {
            guard let record = AXLogicProElements.findControlBarCheckbox(
                named: AXLocalePolicy.transportRecordControl, runtime: runtime
            ) else { return false }
            _ = AXHelpers.performAction(record, kAXPressAction, runtime: runtime.ax)
        }
        return ReadbackPoll.until(bound: 240_000, step: 8_000, confirm: false) {
            transportRecordingState(runtime: runtime) == prior
        }
    }

    /// Counts the key posts a toggle makes, so a refusal can be told from a refusal after a write.
    final class KeyPostCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var posts = 0

        var count: Int { lock.withLock { posts } }

        func increment() { lock.withLock { posts += 1 } }

        func counting(_ base: AXMouseHelper.Runtime) -> AXMouseHelper.Runtime {
            AXMouseHelper.Runtime(
                postMouseEvent: base.postMouseEvent,
                postKeyEvent: { [self] code in
                    lock.withLock { posts += 1 }
                    return base.postKeyEvent(code)
                },
                postUnicodeScalar: base.postUnicodeScalar,
                sleepMicros: base.sleepMicros,
                postFlaggedKeyEvent: { [self] code, flags in
                    lock.withLock { posts += 1 }
                    return base.postFlaggedKeyEvent(code, flags)
                },
                prepareMouseClick: base.prepareMouseClick,
                inputSource: base.inputSource,
                canPost: base.canPost,
                armKeyAssignment: base.armKeyAssignment
            )
        }
    }

    typealias TrackToggleRung = (
        name: String,
        pollMs: Int,
        actuate: (_ pollMatched: (Int) -> Bool) -> RungOutcome
    )

    /// Per-op coordinate-free ladder. AXPress is always the natural primary
    /// (cheap; its return code is ignored and only read-back decides success).
    /// Mute/solo/arm add an exclusive-select-then-keyboard rung whose
    /// synthetic key is gated by: exclusive selection re-confirmed ATOMICALLY
    /// before the post (#4/#5), a safe keyboard focus (#6), and — for arm — a
    /// valid, non-bare key chord (#7). Any gate failing ⇒ the rung REFUSES (fails
    /// closed) without posting a key.
    static func trackToggleLadder(
        button: AXUIElement,
        buttonName: String,
        index: Int,
        desired: Bool,
        readValue: @escaping () -> Bool?,
        runtime: AXLogicProElements.Runtime,
        keyRuntime: AXMouseHelper.Runtime,
        processRuntime: ProcessUtils.Runtime,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        includePress: Bool = true,
        backgroundOnly: Bool = false,
        captureSelection: ((ToggleSelection) -> Void)? = nil,
        onSelectionWrite: (() -> Void)? = nil,
        onKeyPosting: ((KeyCommandInputSource.Posting) -> Void)? = nil
    ) -> [TrackToggleRung] {
        let pressRung: TrackToggleRung = ("press", 250, { _ in
            if let pair = TrackRailSession.selection?.pairing, !pair.owns(index) {
                return .refused(selectionNotExclusiveRefusal(index: index, check: "pair_changed_before_press"))
            }
            if ControlSelection.headerOnly && !ControlSelection.headerWriteAllowed(index, runtime: runtime) {
                return .refused(ToggleSelection(runtime: runtime) == nil
                    ? unreadableSelectionRefusal() : selectionNotExclusiveRefusal(index: index, check: "header_write_guard"))
            }
            let directed = ControlSelection.directedButton(index, name: buttonName, runtime: runtime)
            let control = directed ?? button
            if directed != nil || backgroundOnly || ControlSelection.backgroundTrackWrite(runtime) {
                let value = AXHelpers.getValue(control, runtime: runtime.ax)
                let current: Bool?
                switch (value as? String)?.lowercased() {
                case "on": current = true
                case "off": current = false
                default: current = AXValueExtractors.buttonState(from: value)
                }
                guard let current else {
                    return .refused(RungRefusal(error: .readbackUnavailable,
                        hint: "The track button state is unreadable.", extras: ["write_attempted": false]))
                }
                if current == desired { return .alreadyLanded }
                if directed == nil && buttonName == AXLocalePolicy.trackRecordButton.canonical {
                    // LB-75: a header switch ignores an unfocused press. Reading its
                    // own help primes it behind another app. Do not revisit the row.
                    _ = AXHelpers.getHelp(control, runtime: runtime.ax)
                }
            }
            _ = AXHelpers.performAction(control, kAXPressAction, runtime: runtime.ax)
            return .actuated
        })

        // An inert header press must not trigger a global shortcut while
        // another application receives typing. Try the mapped strip even
        // when a foreground header press was remembered as inert.
        if backgroundOnly || ControlSelection.backgroundTrackWrite(runtime) { return [pressRung] }

        func retryingKeyOutcome(
            keyCode: CGKeyCode,
            flags: CGEventFlags,
            pollMatched: (Int) -> Bool,
            postKey: () -> Void
        ) -> RungOutcome {
            // A directed press that did nothing is not permission to retarget the keyboard.
            if ControlSelection.headerOnly {
                return .refused(ToggleSelection(runtime: runtime) == nil
                    ? unreadableSelectionRefusal() : selectionNotExclusiveRefusal(index: index, check: "header_only_key_fallback"))
            }
            if ControlSelection.directedToggle && !ControlSelection.keyTargets(index, runtime: runtime) {
                return .exhausted
            }
            // Asked before focus, selection or input source is touched: a key macOS will discard
            // must not cost a selection write, and the router must not wait on a key that never
            // reaches Logic.
            guard keyRuntime.canPost() else {
                return .refused(postEventDeniedRefusal(index: index))
            }
            if let refusal = syntheticKeyFocusRefusal(runtime: runtime, preparingTracksFor: processRuntime) {
                return .refused(refusal)
            }
            // Refuse before any temporary selection. The async caller can now
            // press Select or keep the Mixer open across selection and posting.
            if let origin = ControlSelection.toggleOrigin, origin.mixer == nil {
                return .refused(selectionNotExclusiveRefusal(index: index, check: "origin_without_mixer"))
            }
            if !ControlSelection.directedToggle, let refusal = confirmExclusiveSelectionRefusal(
                index: index,
                runtime: runtime,
                processRuntime: processRuntime,
                sleepMicros: keyRuntime.sleepMicros,
                captureSelection: captureSelection,
                onSelectionWrite: onSelectionWrite
            ) { return .refused(refusal) }

            /// What one attempt inside the layout switch came to.
            enum KeyAttempt { case alreadyDesired, refused(RungRefusal), posted(landed: Bool) }

            /// The live gates, read in this order directly in front of a post: the value (a late
            /// read-back must never turn a landed toggle into a second toggle), the rail and the
            /// control the result is read from, the focus, and last whether Logic owns the keyboard.
            func gates() -> KeyAttempt? {
                if readValue() == desired { return .alreadyDesired }
                guard (TrackRailSession.selection == nil && ControlSelection.pressedTrack == index) || ControlSelection.mixerTargets(index, runtime: runtime, beforeKey: true) else {
                    return .refused(selectionNotExclusiveRefusal(index: index, check: "mixer_target_before_key"))
                }
                guard TrackRailSession.fresh({
                    selectionIsExclusive(index: index, runtime: runtime, owning: button)
                }) else {
                    return .refused(selectionNotExclusiveRefusal(index: index, check: "rail_and_control_before_key"))
                }
                if let refusal = syntheticKeyFocusRefusal(runtime: runtime) {
                    return .refused(refusal)
                }
                guard processRuntime.logicIsFrontmost() else {
                    return .refused(logicNotFrontmostRefusal(index: index))
                }
                return nil
            }

            for attempt in 0..<syntheticKeyRetryAttempts {
                // The key and the read-back that must see Logic handle it run under a layout that
                // types the key's letter. The switch waits before the post, so every gate is read
                // inside it, directly in front of the post (2026-12-08 review IME-01). Under an
                // ASCII-capable source nothing is selected and the order is the one it always was.
                // Round 2 review IME-08: a toggle that published in the retry gap is credited before
                // any source read, so a switch that then fails or is refused cannot mask it.
                if readValue() == desired { return attempt == 0 ? .alreadyLanded : .landed }
                let outcome = keyRuntime.inputSource.withKeyCommandLayout(
                    keyCode: keyCode, flags: flags, includeControlChords: true,
                    settleAfter: { if case .posted = $0 { return true } else { return false } }, {
                    () -> KeyAttempt in
                    if let stop = gates() { return stop }
                    postKey()
                    return .posted(landed: pollMatched(syntheticKeyRetryPollMs))
                })
                switch outcome {
                case let .refused(refusal):
                    return .refused(keyCommandInputSourceRefusal(index: index, refusal: refusal))
                case let .posted(attemptOutcome, posting):
                    onKeyPosting?(posting)
                    // IME-02: the user's source did not come back. Stop here, whatever the key
                    // did: another attempt would read the layout left behind as the user's source.
                    if case let .switched(_, _, restore) = posting, !restore.restored {
                        switch attemptOutcome {
                        case .posted(landed: true): return .landed
                        case .alreadyDesired: return attempt == 0 ? .alreadyLanded : .landed
                        default: return .refused(inputSourceRestoreFailedRefusal(index: index, posting: posting))
                        }
                    }
                    switch attemptOutcome {
                    case .alreadyDesired: return attempt == 0 ? .alreadyLanded : .landed
                    case let .refused(refusal): return .refused(refusal)
                    case .posted(landed: true): return .landed
                    case .posted(landed: false): break
                    }
                }
                if attempt < syntheticKeyRetryAttempts - 1 {
                    keyRuntime.sleepMicros(syntheticKeyRetrySettleMicros)
                }
            }
            return .exhausted
        }

        switch buttonName {
        case UIFlow.solo.canonical:
            let keyRung: TrackToggleRung = ("keyboard-solo", syntheticKeyRetryPollMs, { poll in
                retryingKeyOutcome(keyCode: trackSoloKeyCode, flags: [], pollMatched: poll) {
                    _ = keyRuntime.postKeyEvent(trackSoloKeyCode)
                }
            })
            return UIFlow.soloPaths.compactMap { rung -> TrackToggleRung? in
                switch rung {
                case .press: return includePress ? pressRung : nil
                case .keyboard: return keyRung
                }
            }
        case UIFlow.mute.canonical:
            let keyRung: TrackToggleRung = ("keyboard-mute", syntheticKeyRetryPollMs, { poll in
                retryingKeyOutcome(keyCode: trackMuteKeyCode, flags: [], pollMatched: poll) {
                    _ = keyRuntime.postKeyEvent(trackMuteKeyCode)
                }
            })
            return UIFlow.mutePaths.compactMap { rung -> TrackToggleRung? in
                switch rung {
                case .press: return includePress ? pressRung : nil
                case .keyboard: return keyRung
                }
            }
        case AXLocalePolicy.trackRecordButton.canonical:
            let keyRung: TrackToggleRung = ("keyboard-arm", syntheticKeyRetryPollMs, { poll in
                // #7 configurable chord — a present-but-invalid override is a
                // config error, never a silent fallback to the default chord.
                var code: CGKeyCode
                var flags: CGEventFlags
                switch resolveArmChord(environment: environment) {
                case .resolved(let resolvedCode, let resolvedFlags):
                    code = resolvedCode
                    flags = resolvedFlags
                case .invalidKeyCode(let bad):
                    return .refused(armConfigInvalidRefusal(
                        reason: "\(armKeyCodeEnvVar)=\"\(bad)\" is not a valid decimal virtual keycode"
                    ))
                case .invalidModifierToken(let bad):
                    return .refused(armConfigInvalidRefusal(
                        reason: "\(armKeyModifiersEnvVar) contains an unknown modifier token \"\(bad)\""
                    ))
                }
                // Without an override the key is the one Logic has assigned to the command. A chord that is not
                // confirmed as that one can belong to another command here, so it is not posted (#2042).
                if environment[armKeyCodeEnvVar] == nil, environment[armKeyModifiersEnvVar] == nil {
                    switch keyRuntime.armKeyAssignment() {
                    case let .chord(assignedCode, assignedFlags): (code, flags) = (assignedCode, assignedFlags)
                    case .unassigned: return .refused(armKeyNotAssignedRefusal(tableRead: true))
                    case .unreadable: return .refused(armKeyNotAssignedRefusal(tableRead: false))
                    }
                }
                // A bare (no-modifier) arm key is unsafe: bare 'r' IS transport
                // Record, and any bare key is a global single-key command. Refuse
                // it — the default chord (Ctrl+Shift+E) carries modifiers, so only
                // an explicit empty-modifier override reaches here.
                if armChordModifiersAreUnsafe(flags) {
                    return .refused(armConfigInvalidRefusal(
                        reason: "a bare arm key with no modifiers is unsafe (bare 'r' starts transport "
                            + "recording; any bare key triggers a global command) — configure a modifier chord"
                    ))
                }
                return retryingKeyOutcome(keyCode: code, flags: flags, pollMatched: poll) {
                    _ = keyRuntime.postFlaggedKeyEvent(code, flags)
                }
            })
            return UIFlow.armPaths.compactMap { rung -> TrackToggleRung? in
                switch rung {
                case .press: return includePress ? pressRung : nil
                case .keyboard: return keyRung
                }
            }
        default:
            return [pressRung]
        }
    }

    /// Exclusive single-track selection guard. Keyboard mute/solo/arm act on the
    /// SELECTED track, so before posting any key we (1) activate Logic, (2) drive
    /// the AX `AXSelectedChildren` selection path, and (3) READ BACK that the target —
    /// and ONLY the target — is selected. Returns false (⇒ the key is NOT
    /// posted, so a wrong/multi selection can never toggle the wrong track)
    /// until exclusivity is confirmed within a bounded settle budget.
    static func confirmExclusiveSelection(
        index: Int,
        runtime: AXLogicProElements.Runtime,
        heldHeader: AXUIElement? = nil,
        permittingWrite: (() -> Bool)? = nil,
        willWrite: (() -> Void)? = nil,
        validateSelection: AXLogicProElements.SelectionWriteGuard? = nil
    ) -> Bool {
        if ControlSelection.pressedTrack == index, heldHeader == nil,
           let rail = ToggleSelection(runtime: runtime), rail.headers.indices.contains(index) {
            return rail.selected == rail.headers.indices.map { $0 == index }
                && (permittingWrite?() ?? true) && (validateSelection?(rail.rail, rail.headers[index]) ?? true)
        }
        // A Mixer write that did not settle on the held header is not a selection to confirm by
        // ordinal: the row may now hold another header.
        // A write the guard refused means the selection it was checked against changed: refuse.
        // A write Logic rejected while the guard allowed it is left to the read-back below, as
        // without a guard: a target that already is the only selected row needs no write.
        var guardRefused = false
        let guarded = validateSelection.map { validate -> AXLogicProElements.SelectionWriteGuard in
            { rail, header in
                let allowed = validate(rail, header)
                if !allowed { guardRefused = true }
                return allowed
            }
        }
        let outcome = AXLogicProElements.selectTrackOutcome(at: index, runtime: runtime,
            heldHeader: heldHeader, permittingWrite: permittingWrite, willWrite: willWrite,
            validateSelection: guarded)
        guard outcome != .mixerUnsettled, !guardRefused else { return false }
        if case .mixerRefused = outcome { return false }
        var permitted = true
        let exclusive = ReadbackPoll.until(bound: 240_000, step: 8_000, confirm: false) {
            guard permittingWrite?() ?? true else { permitted = false; return true }
            return selectionIsExclusive(index: index, runtime: runtime)
        }
        return exclusive && permitted
    }

    /// Read-only exclusivity predicate: the target — and ONLY the target — is
    /// selected. #5 fail-closed on uncertainty: EVERY non-target header must
    /// report a DEFINITIVE `AXSelected == false`; any nil/unreadable non-target
    /// selection state means we cannot PROVE it is unselected, so exclusivity is
    /// treated as UNPROVEN (returns false) rather than optimistically ignored. The
    /// target itself must read a definitive `true`.
    static func selectionIsExclusive(
        index: Int,
        runtime: AXLogicProElements.Runtime,
        owning control: AXUIElement? = nil
    ) -> Bool {
        if let control {
            guard let live = ToggleSelection(runtime: runtime), live.headers.indices.contains(index) else {
                Log.info("Toggle key refused: unreadable rail or missing row \(index)", subsystem: "ax")
                return false
            }
            guard AXLogicProElements.isElement(control, within: live.headers[index], runtime: runtime) else {
                Log.info("Toggle key refused: control ownership unproven for row \(index)", subsystem: "ax")
                return false
            }
            let exclusive = live.selected == live.headers.indices.map { $0 == index }
            if !exclusive { Log.info("Toggle key refused: rail selection \(live.selected), expected row \(index)", subsystem: "ax") }
            return exclusive
        }
        let headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
        guard index >= 0, index < headers.count else { return false }
        let states = headers.map { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) }
        return selectionStatesAreExclusive(states, index: index)
    }

    /// Skipping Select requires an exclusive header and agreement from any visible Mixer.
    static func isNotSelectedAlone(_ header: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        guard let rail = ToggleSelection(runtime: runtime),
              let index = rail.headers.firstIndex(where: { CFEqual($0, header) }) else { return true }
        guard selectionStatesAreExclusive(rail.selected, index: index) else { return true }
        if let selected = ExactTrackNameAdapter.coupledStripSelected(for: header) { return !selected }
        return !ControlSelection.mixerTargets(index, runtime: runtime, allowAbsent: true)
    }

    /// The same predicate over states already read: the target reads `true` and every other row
    /// reads a definitive `false`.
    static func selectionStatesAreExclusive(_ states: [Bool?], index: Int) -> Bool {
        guard index >= 0, index < states.count, states[index] == true else { return false }
        return states.enumerated().allSatisfy { offset, state in
            offset == index || state == false
        }
    }

    /// Confirm exclusive selection with an ATOMIC re-check immediately before the
    /// key post (#4 TOCTOU): a second `confirmExclusiveSelection` right before the
    /// caller posts the key. Returns a distinct `selection_not_exclusive` refusal
    /// (#9) — NOT the generic write-fail hint — when exclusivity cannot be
    /// (re)proven, so the key is never posted onto a wrong/multi selection.
    /// nil ⇒ safe to post.
    static func confirmExclusiveSelectionRefusal(
        index: Int,
        runtime: AXLogicProElements.Runtime,
        processRuntime: ProcessUtils.Runtime,
        sleepMicros: (useconds_t) -> Void,
        captureSelection: ((ToggleSelection) -> Void)? = nil,
        onSelectionWrite: (() -> Void)? = nil
    ) -> RungRefusal? {
        // Logic is brought to the front only when a read says it is not there. Activation costs about
        // 135 ms (AppKit activate plus an osascript) and does nothing for a Logic that already owns
        // the keyboard; whether it does is `logicIsFrontmost`, the same read the gates below use.
        // A read that is false at any later point of the wait below activates at that point, once.
        var activated = false
        func activateOnce() {
            guard !activated else { return }
            activated = true
            _ = ProcessUtils.activateLogicPro(runtime: processRuntime)
        }
        if !processRuntime.logicIsFrontmost() { activateOnce() }

        // Frontmost is observed, not slept for: two consecutive positive reads, one poll step
        // apart, with the old two-second ceiling. Once frontmost reads stable, the key window and
        // keyboard focus are polled for with the same full 800 ms bound the fixed wait had, and
        // the poll returns as soon as they read ready. That wait is never cut short by what is left
        // of the ceiling, so a key window that appears just after the ceiling is still seen before
        // the checks below run. Its sleeps are counted against the ceiling, so a Logic that keeps
        // losing the front cannot repeat it for ever: the worst case is the two-second ceiling
        // plus one last full key-window wait. The key is only ever posted after the checks below
        // succeed.
        var stablePolls = 0
        var elapsedMicros: useconds_t = 0
        var frontmostSettled = false
        while elapsedMicros < logicFrontmostStabilityTimeoutMicros {
            let frontmostNow = processRuntime.logicIsFrontmost()
            if !frontmostNow { activateOnce() }
            stablePolls = frontmostNow ? stablePolls + 1 : 0
            if stablePolls >= logicFrontmostStabilityPollCount {
                _ = awaitLogicKeyWindowReady(
                    runtime: runtime, processRuntime: processRuntime,
                    sleepMicros: { micros in
                        sleepMicros(micros)
                        elapsedMicros += micros
                    }
                )
                frontmostSettled = processRuntime.logicIsFrontmost()
                if frontmostSettled { break }
                stablePolls = 0
                if elapsedMicros >= logicFrontmostStabilityTimeoutMicros { break }
            }
            sleepMicros(logicFrontmostPollIntervalMicros)
            elapsedMicros += logicFrontmostPollIntervalMicros
        }
        guard frontmostSettled else { return logicNotFrontmostRefusal(index: index) }
        let prior: ToggleSelection?
        if let captureSelection {
            // Activation can put a text editor in front. Refuse before even looking
            // up the rail, since touching a header can end the edit.
            if let refusal = syntheticKeyFocusRefusal(runtime: runtime) { return refusal }
            guard let snapshot = ControlSelection.toggleOrigin?.rail ?? ToggleSelection(runtime: runtime),
                  snapshot.headers.indices.contains(index)
            else {
                return unreadableSelectionRefusal()
            }
            captureSelection(snapshot)
            prior = snapshot
        } else {
            prior = nil
        }
        // Start from the original selection. Only a verified Mixer transition
        // advances custody during a twin search. Re-confirm from the target alone.
        let confirmed = TrackRailSession.scoped { () -> Bool in
            let first = prior.map {
                $0.guardWrite(at: index, expecting: $0.selected, runtime: runtime, processRuntime: processRuntime)
            }
            guard confirmExclusiveSelection(index: index, runtime: runtime, willWrite: onSelectionWrite,
                                            validateSelection: first) else { return false }
            let second = prior.map { snapshot in
                snapshot.guardWrite(at: index, expecting: snapshot.headers.indices.map { $0 == index },
                                    runtime: runtime, processRuntime: processRuntime)
            }
            return confirmExclusiveSelection(index: index, runtime: runtime, willWrite: onSelectionWrite,
                                             validateSelection: second)
        }
        guard confirmed else {
            return selectionNotExclusiveRefusal(index: index, check: "exclusive_selection_confirmation")
        }
        guard processRuntime.logicIsFrontmost() else {
            return logicNotFrontmostRefusal(index: index)
        }
        return nil
    }

    /// What Logic's keyboard focus is, as far as AX can tell.
    ///
    /// One reading with two consumers: `syntheticKeyFocusRefusal` posts a key only on
    /// `.notTextEditing`, and the background `StatePoller` loop yields its tick on `.textEditing`
    /// (#1079). The rule lives here once so the two cannot disagree about what a text field is.
    enum LogicKeyboardFocus: Equatable, Sendable {
        /// Where the reading stopped. A stage that did not read says nothing about the focus.
        enum UnreadableStage: Equatable, Sendable, CaseIterable {
            case appRoot
            case focusedElement
            case focusStatus
            case role
            /// The insertion-point read failed with a status that is not an answer of absence.
            case insertionPoint
        }

        /// The focused element edits text. `byInsertionPoint` is false when its role is an
        /// editable one and true when only a text insertion point gave it away.
        case textEditing(role: String, byInsertionPoint: Bool)
        /// A focused element of a non-text role answers a text insertion point, but AX reads both
        /// its AXSelectedTextRange and AXValue as not settable (the Logic 13 channel-strip group).
        /// It does not edit text, so a synthetic key or a background read need not yield to it.
        /// It is not `.notTextEditing` either: a reader that lends such a focus only under its
        /// passive witness (`PassiveMixerReadFocus`, the header and routing witnesses) still
        /// requires that witness, so window, document, strip and value custody stay enforced.
        case passiveInsertionPoint(role: String)
        /// The focused element and its role were read, and it does not edit text.
        case notTextEditing
        /// No editor, but also no known recipient for a key.
        case noFocus
        case unreadable(UnreadableStage)

        /// The read rules out a text editor. It does not by itself authorize a key.
        var readsAsNoEditor: Bool {
            switch self {
            case .noFocus, .notTextEditing, .passiveInsertionPoint: return true
            case .textEditing, .unreadable: return false
            }
        }
    }

    /// Keep a missing payload distinct from Logic explicitly reporting no focused element.
    enum ProjectFocus {
        case element(AXUIElement)
        case absent(AXUIElement)
        case missing
        case failed(AXHelpers.AXStatusError)
    }

    static func projectFocus(_ app: AXUIElement, runtime: AXLogicProElements.Runtime,
                             target: AXUIElement? = nil, screen: [[String: Any]]? = nil,
                             allowEmptyProjectFocus: Bool = false) -> ProjectFocus {
        func read() -> Result<AXUIElement?, AXHelpers.AXStatusError> {
            AXHelpers.getAttributeResult(app, kAXFocusedUIElementAttribute, runtime: runtime.ax)
        }
        switch read() {
        case .success(let element?): return .element(element)
        case .success(nil): return .missing
        case .failure(let error):
            guard error.raw == AXError.noValue.rawValue,
                  let pid = runtime.logicProPID(),
                  case .found(let project) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                  target.map({ CFEqual(project, $0) }) ?? true,
                  AXLogicProElements.hasLocalizedArrangeWindowTitle(project, runtime: runtime.ax)
                    || AXLogicProElements.hasTrackHeadersGroup(project, runtime: runtime.ax)
            else { return .failed(error) }
            func ownsWindow() -> Bool {
                for key in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                    let value: Result<AXUIElement?, AXHelpers.AXStatusError> =
                        AXHelpers.getAttributeResult(app, key, runtime: runtime.ax)
                    guard case .success(let window?) = value, CFEqual(window, project) else { return false }
                }
                return true
            }
            guard ownsWindow(), !AXLogicProElements.dialogPresent(runtime: runtime) else { return .failed(error) }
            // Logic 13 can open a project with a focused window and no focused element.
            // Prove that no menu or sheet owns the focus between the two no-value reads.
            if allowEmptyProjectFocus {
                guard case .found(let verified) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
                      CFEqual(verified, project),
                      case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(project, runtime: runtime),
                      !document.isEmpty,
                      let bar = AXLogicProElements.getMenuBar(runtime: runtime),
                      case .success(let items) = AXHelpers.childrenResult(bar, runtime: runtime.ax), !items.isEmpty,
                      items.allSatisfy({ item in
                          let selected: Result<Bool?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                            item, kAXSelectedAttribute as String, runtime: runtime.ax)
                          guard case .success(.some(false)) = selected else { return false }
                          return true
                      })
                else { return .failed(error) }
                for owner in [app, project] {
                    guard case .success(let children) = AXHelpers.childrenResult(owner, runtime: runtime.ax),
                          children.allSatisfy({ child in
                              guard let role = AXHelpers.getRole(child, runtime: runtime.ax) else { return false }
                              return role != kAXMenuRole as String && role != kAXSheetRole as String
                          }) else { return .failed(error) }
                }
            }
            if let windows = screen ?? runtime.onScreenWindowList() {
                guard LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0 else { return .failed(error) }
            } else if !allowEmptyProjectFocus { return .failed(error) }
            guard case .failure(let second) = read(), second.raw == AXError.noValue.rawValue,
                  ownsWindow(), runtime.logicProPID() == pid else { return .failed(error) }
            return .absent(project)
        }
    }

    /// Reads Logic's focused UI element (the application element's `AXFocusedUIElement`) and
    /// classifies it: an editable text surface (rename field, Notes, search/combo box) by role, or
    /// an element of another role that exposes a text insertion point unless AX reads both its
    /// AXSelectedTextRange and AXValue as not settable (`.passiveInsertionPoint`, the Logic 13
    /// channel-strip group).
    static func readLogicKeyboardFocus(
        runtime: AXLogicProElements.Runtime, target: AXUIElement? = nil, allowEmptyProjectFocus: Bool = false
    ) -> LogicKeyboardFocus {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            return .unreadable(.appRoot)
        }
        switch projectFocus(app, runtime: runtime, target: target, allowEmptyProjectFocus: allowEmptyProjectFocus) {
        case .element(let element):
            let focus = readLogicKeyboardFocus(of: element, runtime: runtime)
            if case .textEditing(let role, _) = focus, let witness = SessionPopulationObservation.EditingFocus.current {
                // Logic's editor of a name is a text field inside the name's own text field. The place is what holds both.
                var place: AXUIElement? = AXHelpers.getAttribute(element, kAXParentAttribute as String, runtime: runtime.ax)
                var placeRole = place.flatMap { AXHelpers.getRole($0, runtime: runtime.ax) }
                if placeRole == kAXTextFieldRole as String, let name = place {
                    place = AXHelpers.getAttribute(name, kAXParentAttribute as String, runtime: runtime.ax)
                    placeRole = place.flatMap { AXHelpers.getRole($0, runtime: runtime.ax) }
                }
                witness.record(role: role, parent: placeRole)
            }
            return focus
        case .absent: return .noFocus
        case .missing: return .unreadable(.focusedElement)
        case .failed(let error):
            // Only the legacy -25200 path may try to establish unnamed Tracks focus.
            return .unreadable(error.raw == AXError.failure.rawValue ? .focusedElement : .focusStatus)
        }
    }

    /// Classify this retained focus witness, not a second app-focused lookup.
    static func readLogicKeyboardFocus(
        of focused: AXUIElement, runtime: AXLogicProElements.Runtime
    ) -> LogicKeyboardFocus {
        guard let role = AXHelpers.getRole(focused, runtime: runtime.ax) else {
            return .unreadable(.role)
        }
        let editableRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String
        ]
        if editableRoles.contains(role) {
            return .textEditing(role: role, byInsertionPoint: false)
        }
        // Only "this element has no insertion point" (attributeUnsupported, noValue) or a value
        // that is not a number means no insertion point. Any other status (cannotComplete,
        // failure, illegalArgument, ...) is a read that did not happen and proves nothing.
        let insertionPoint: Result<NSNumber?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            focused, kAXInsertionPointLineNumberAttribute, runtime: runtime.ax
        )
        switch insertionPoint {
        case .failure(let error):
            return error.isDefinitiveAbsence ? .notTextEditing : .unreadable(.insertionPoint)
        case .success(let value):
            if value == nil { return .notTextEditing }
        }
        // An insertion point alone does not prove an editable surface. Measured on Logic 13
        // (2026-11-16): a focused mixer channel-strip group (AXLayoutItem) answers
        // AXInsertionPointLineNumber=0 and AXSelectedTextRange={0,0}, yet neither AXValue nor
        // AXSelectedTextRange is settable on it, while a focused text field reports both settable.
        // Only a read `false` for both rules the surface out; an unreadable claim keeps it editing.
        let rangeSettable = AXHelpers.isAttributeSettable(
            focused, kAXSelectedTextRangeAttribute, runtime: runtime.ax
        )
        let valueSettable = AXHelpers.isAttributeSettable(
            focused, kAXValueAttribute, runtime: runtime.ax
        )
        if rangeSettable == false, valueSettable == false {
            return .passiveInsertionPoint(role: role)
        }
        return .textEditing(role: role, byInsertionPoint: true)
    }

    /// #6 — refuse a synthetic global command key when Logic's keyboard focus is
    /// NOT known-safe: a modal/sheet is present, the focus does not read, or the
    /// focused element is an editable text surface (`readLogicKeyboardFocus`).
    /// Posting 'm', 's', or the arm chord into such focus would type text or
    /// trigger the wrong command. Returns a refusal (⇒ do NOT post the key);
    /// nil ⇒ the focus read and is not a text surface.
    /// Mute, Solo, and arm all use this gate before their synthetic key rung.
    static func syntheticKeyFocusRefusal(
        runtime: AXLogicProElements.Runtime, preparingTracksFor process: ProcessUtils.Runtime? = nil
    ) -> RungRefusal? {
        if AXLogicProElements.dialogPresent(runtime: runtime) {
            return unsafeFocusRefusal(reason: "a modal dialog or sheet is present", focus: "modal")
        }
        switch readLogicKeyboardFocus(runtime: runtime) {
        case .noFocus:
            // Only the preparation step may acquire the area. The final post gate is read-only.
            if let process, process.logicIsFrontmost(), focusTracksArea(runtime, fromNoFocus: true) != nil {
                return nil
            }
            return unsafeFocusRefusal(reason: "no focused area can receive the key", focus: "no_receiving_area")
        case .unreadable(.appRoot):
            return unsafeFocusRefusal(
                reason: "the Logic application root is unreadable — focus safety cannot be proven",
                focus: "app_root_unreadable"
            )
        case .unreadable(.focusedElement), .unreadable(.focusStatus):
            return unsafeFocusRefusal(
                reason: "Logic's focused element is unreadable — focus safety cannot be proven",
                focus: "focus_unreadable"
            )
        case .unreadable(.role):
            return unsafeFocusRefusal(
                reason: "the focused element's role is unreadable — focus safety cannot be proven",
                focus: "role_unreadable"
            )
        case .unreadable(.insertionPoint):
            return unsafeFocusRefusal(
                reason: "the focused element's insertion point is unreadable — focus safety cannot be proven",
                focus: "insertion_point_unreadable"
            )
        case .textEditing(let role, byInsertionPoint: false):
            return unsafeFocusRefusal(
                reason: "an editable text field is focused (role \(role))", focus: role
            )
        case .textEditing(let role, byInsertionPoint: true):
            return unsafeFocusRefusal(
                reason: "a text-editing surface with an insertion point is focused",
                focus: role
            )
        case .notTextEditing, .passiveInsertionPoint:
            return nil
        }
    }

    /// The active macOS keyboard input source, or nil when it cannot be read.
    ///
    /// Load-bearing for every rung that posts a synthetic key. Measured 2026-09-14: with
    /// `com.apple.inputmethod.Korean.2SetKorean` active, a chord posted as virtual key 14 with
    /// control+shift arrives at Logic as `⌃⇧ㄷ` — the Hangul character on that physical key — and
    /// matches no key command. Logic's own Learn records it the same way, writing `⌃⇧ㄷ` into the
    /// key field. The keystroke is DELIVERED (a bare spacebar toggles play under the same source);
    /// it is the character it carries that changes. Four operations moved from refusing to
    /// qualifying between two sweeps that differed in nothing else.
    static func activeInputSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    /// Whether `id` is a plain Latin keyboard LAYOUT rather than an input METHOD.
    ///
    /// Deliberately narrow: `com.apple.keylayout.*` is a layout that delivers the character its key
    /// carries, and anything else — every `inputmethod` — composes. A Latin layout that REMAPS
    /// letters (Dvorak, AZERTY) is still `keylayout` and is not flagged here, because it was not
    /// measured and guessing at it would put a wrong sentence in a hint.
    static func inputSourceDeliversLatinKeys(_ id: String?) -> Bool {
        guard let id else { return true }
        return id.hasPrefix("com.apple.keylayout.")
    }

    /// The sentence appended to a synthetic-key failure when the input source can explain it.
    /// Empty when the source is a Latin layout or could not be read — an unread source is not
    /// evidence of anything and must not be blamed.
    static func inputSourceHintSuffix(_ id: String? = activeInputSourceID()) -> String {
        guard let id, !inputSourceDeliversLatinKeys(id) else { return "" }
        return " The active macOS input source is '\(id)', which composes characters: a synthetic "
            + "key carrying a letter reaches Logic as that source's character (Ctrl+Shift+E arrives "
            + "as \(AXLocalePolicy.koreanTwoSetControlShiftE) under 2-set Korean) and matches no key command. "
            + "This invocation terminated without posting another key."
    }

    /// Fail-closed hint (read-back never flipped). Arm points the operator at
    /// the required "Toggle Track Record Enable" key-command assignment — the
    /// only coordinate-free arm path on Logic 12.x.
    static func trackToggleFailHint(buttonName: String, index: Int, desired: Bool) -> String {
        trackToggleFailHintBody(buttonName: buttonName, index: index, desired: desired)
            + inputSourceHintSuffix()
    }

    /// The exhausted ladder's hint, naming the input source the key commands were read through.
    /// A key that went out under a layout selected in place of the user's source is said to have,
    /// so the user's source is not blamed for a key it never typed.
    static func trackToggleFailHint(
        buttonName: String, index: Int, desired: Bool, keysPosted: Int,
        posting: KeyCommandInputSource.Posting?, source: CGEventChannel.InputSourceReading?
    ) -> String {
        let body = trackToggleFailHintBody(buttonName: buttonName, index: index, desired: desired)
        guard keysPosted > 0 else { return body }
        let name = KeyCommandInputSource.name(source)
        switch posting {
        case let .switched(originalID, layoutID, restore)?:
            let restored = restore.restored
                ? "\(originalID) reads as current again"
                : "selecting \(originalID) back did not read back: the input source reads "
                    + "\(KeyCommandInputSource.name(restore.after))"
            return body + " Key command not observed after \(keysPosted) key post(s); active input source "
                + "\(originalID). Each key went out under \(layoutID), selected in its place, and "
                + "\(restored)."
        case .asciiSource?, .notALetter?:
            return body + " Key command not observed after \(keysPosted) key post(s); active input source "
                + "\(name)." + inputSourceHintSuffix(source?.id)
        case nil:
            return body + inputSourceHintSuffix(source?.id)
        }
    }

    /// The reply fields naming how the ladder's key commands were posted.
    static func keyCommandExtras(
        keysPosted: Int, posting: KeyCommandInputSource.Posting?,
        source: CGEventChannel.InputSourceReading?
    ) -> [String: Any] {
        guard keysPosted > 0 else { return [:] }
        var extras: [String: Any] = [
            "keys_posted": keysPosted,
            "input_source_id": KeyCommandInputSource.name(source),
        ]
        if case let .switched(originalID, layoutID, restore)? = posting {
            extras["input_source_switched"] = true
            extras["input_source_before"] = originalID
            extras["input_source_switched_to"] = layoutID
            extras["input_source_restored"] = restore.restored
        } else if posting != nil {
            extras["input_source_switched"] = false
        }
        return extras
    }

    /// The user's input source did not read back after a key went out under a switched layout. The
    /// retry stops and no other channel is tried (`fallback_unsafe`).
    static func inputSourceRestoreFailedRefusal(index: Int, posting: KeyCommandInputSource.Posting) -> RungRefusal {
        RungRefusal(
            error: .axWriteFailed,
            hint: "track \(index): the key command was not observed, and the input source could not be "
                + "selected back afterwards. \(restoreFailedSentence(posting)) No further key was posted.",
            extras: terminalNoHumanExtras(restoreFailedExtras(posting).merging([
                "fallback_unsafe": true, "write_attempted": true,
            ]) { _, new in new })
        )
    }

    /// The reply fields for a key that went out under a switched layout whose restore did not read
    /// back; empty otherwise. Added to State A too: the toggle landed and the source is left changed.
    static func restoreFailedExtras(_ posting: KeyCommandInputSource.Posting?) -> [String: Any] {
        guard case let .switched(originalID, layoutID, restore)? = posting, !restore.restored else { return [:] }
        return [
            "input_source_restore_failed": true,
            "input_source_before": originalID,
            "input_source_switched_to": layoutID,
            "input_source_after": KeyCommandInputSource.name(restore.after),
        ]
    }

    static func restoreFailedSentence(_ posting: KeyCommandInputSource.Posting?) -> String {
        guard case let .switched(originalID, layoutID, restore)? = posting, !restore.restored else { return "" }
        return "The key went out under \(layoutID) in place of \(originalID), and selecting \(originalID) back "
            + "did not read back: the input source reads \(KeyCommandInputSource.name(restore.after))."
    }

    /// Nothing was posted: the key's letter could not be put through a layout that types it.
    static func keyCommandInputSourceRefusal(index: Int, refusal: KeyCommandInputSource.Refusal) -> RungRefusal {
        let name = KeyCommandInputSource.name(refusal.source)
        var extras: [String: Any] = [
            "reason": refusal.source == nil ? "input_source_unreadable" : "input_source_blocks_plain_letters",
            "input_source_id": name,
            "write_attempted": false,
        ]
        if let failure = refusal.failure { extras["input_source_switch_failure"] = failure }
        var restored = ""
        if let restore = refusal.restore {
            extras["input_source_restored"] = restore.restored
            restored = restore.restored
                ? " The input source reads \(restore.originalID) again."
                : " Selecting \(restore.originalID) back did not read back: the input source reads "
                    + "\(KeyCommandInputSource.name(restore.after))."
        }
        if let failure = refusal.failure, failure.hasPrefix(LayoutKeyResolver.cannotTypePrefix) {
            let character = failure.dropFirst(LayoutKeyResolver.cannotTypePrefix.count)
            extras["reason"] = "keyboard_layout_cannot_type_key"
            return RungRefusal(
                error: .notSupported,
                hint: "track \(index): key command not posted. The current keyboard layout types '\(character)' "
                    + "on no unmodified key, so the key command bound to it cannot be posted (#1939). The "
                    + "invocation terminated.",
                extras: terminalNoHumanExtras(extras)
            )
        }
        let why = refusal.source == nil
            ? "The active input source did not read, so whether the key would reach Logic as a letter is unknown."
            : "The active input source \(name) is not ASCII-capable, and no ASCII-capable layout that types "
                + "this key's letter could be selected for it (\(refusal.failure ?? "unknown"))."
        return RungRefusal(
            error: .notSupported,
            hint: "track \(index): key command not posted. \(why)\(restored) The key was not posted and the "
                + "invocation terminated.",
            extras: terminalNoHumanExtras(extras)
        )
    }

    private static func trackToggleFailHintBody(
        buttonName: String, index: Int, desired: Bool
    ) -> String {
        switch buttonName {
        case AXLocalePolicy.trackRecordButton.canonical:
            return "record-arm readback never matched after the configured key chord; the invocation "
                + "terminated without posting another key and no verified arm change is claimed."
        case UIFlow.mute.canonical:
            return "track \(index) Mute=\(desired): read-back never matched after AXPress + "
                + "exclusive-select then key 'm' (coordinate-free actuators only)."
        case UIFlow.solo.canonical:
            return "track \(index) Solo=\(desired): read-back never matched after AXPress + "
                + "exclusive-select then key 's' (coordinate-free actuators only)."
        default:
            return "track \(index) \(buttonName)=\(desired): read-back never matched after AXPress "
                + "on the checkbox (coordinate-free actuators only)."
        }
    }

    /// Arm fail-closed hint for the mis-assignment case: the configured key
    /// started transport RECORDING instead of toggling record-enable.
    static func armRecordingStartedHint(index: Int) -> String {
        "arm aborted: the configured key started transport recording instead of arming track "
            + "\(index). The observed recording effect is preserved; the invocation terminated "
            + "without posting a recovery key."
    }

    static func armRecordingStoppedHint(index: Int) -> String {
        "arm aborted: the configured key stopped active transport recording instead of only arming track "
            + "\(index). The observed stopped-recording effect is preserved; the invocation terminated "
            + "without posting a recovery key."
    }

    /// #2 — arm fail-closed hint when the transport Record state is UNREADABLE at
    /// the post-actuate check, so a clean arm cannot be honestly claimed.
    static func armTransportUnknownHint(index: Int) -> String {
        "arm could not be confirmed for track \(index): the transport Record state was UNREADABLE, so "
            + "the server cannot prove the arm key did not instead start transport recording. Fail-closed "
            + "(no State A); the invocation terminated without posting another key."
    }

    /// Logic draws no R on a track that has nothing to record from. Seen on 13.0: every audio track, new ones
    /// too, while the audio device chosen in Logic's settings was not connected.
    static func noRecordButtonRefusal(index: Int) -> ChannelResult {
        .error(HonestContract.encodeStateC(
            error: .elementNotFound,
            hint: "Logic shows no Record button on track \(index), so it cannot be armed as it is. An audio track shows "
                + "one only while it has an input: check that the audio device chosen in Logic's settings is "
                + "connected and that the track's input is not empty. The button can also be hidden in the track "
                + "header configuration. Nothing was pressed or posted.",
            extras: ["track": index, "button": AXLocalePolicy.trackRecordButton.canonical, "write_attempted": false,
                     "arm_error": "no_record_button_on_track"]))
    }

    static func toggleFocusRefusal(runtime: AXLogicProElements.Runtime) -> RungRefusal? {
        guard let refusal = textEditorFocusedRefusal(runtime: runtime) else { return nil }
        // Right after a project was opened Logic 13 names no focused element (-25212). When the checks that
        // let `select` through rule out an editor, a sheet and a menu, the Tracks area is given the focus.
        // The ordinary reading then decides, for the press and for the key.
        if refusal.extras["focus_guard"] as? String == "focus_unreadable", runtime.usesMixerSelection,
           [.noFocus, .notTextEditing].contains(readLogicKeyboardFocus(runtime: runtime, allowEmptyProjectFocus: true)),
           focusTracksArea(runtime) != nil {
            return textEditorFocusedRefusal(runtime: runtime)
        }
        if refusal.extras["focus_guard"] as? String == kAXTextFieldRole as String,
           leaveUnchangedNameField(runtime: runtime) { return nil }
        return refusal
    }

    private static func unreadableSelectionRefusal() -> RungRefusal {
        return RungRefusal(
            error: .selectionNotExclusive,
            hint: "The original track selection could not be read completely. No selection or key was sent.",
            extras: terminalNoHumanExtras([
                "selection_error": "selection_snapshot_unreadable", "fallback_unsafe": true
            ])
        )
    }

    /// #5/#9 — fail closed when exclusive selection cannot be proven.
    static func selectionNotExclusiveRefusal(index: Int, check: String) -> RungRefusal {
        RungRefusal(
            error: .selectionNotExclusive,
            hint: "track \(index) could not be exclusively selected before the key command "
                + "(another track is selected, or the track list or Mixer could not be read). "
                + "The key was not posted and the invocation terminated.",
            extras: terminalNoHumanExtras(["selection_error": "selection_not_exclusive", "selection_check": check])
        )
    }

    static func logicNotFrontmostRefusal(index: Int) -> RungRefusal {
        RungRefusal(
            error: .logicNotFrontmost,
            hint: "track \(index) is exclusively selected, but Logic could not be confirmed frontmost. "
                + "The key was not posted and the invocation terminated after bounded acquisition.",
            extras: terminalNoHumanExtras(["frontmost_error": "logic_not_frontmost"])
        )
    }

    /// #6 — refusal when Logic's keyboard focus is not known-safe for a synthetic
    /// global command key. The key was never posted.
    static func postEventDeniedRefusal(index: Int) -> RungRefusal {
        RungRefusal(
            error: .postEventDenied,
            hint: "track \(index): the remaining route is a synthetic key command, and this process may "
                + "not post events (PostEvent is denied), so macOS would discard the key. Nothing was "
                + "selected, pressed or posted.",
            extras: terminalNoHumanExtras(["write_attempted": false, "events_posted": 0])
        )
    }

    static func unsafeFocusRefusal(reason: String, focus: String) -> RungRefusal {
        RungRefusal(
            error: .unsafeFocusForSyntheticKey,
            hint: "refused to post the track key command: \(reason). The key was not posted and the "
                + "invocation terminated with the observed unsafe focus preserved.",
            extras: terminalNoHumanExtras(["focus_guard": focus])
        )
    }

    /// A track toggle acts only on a focus that READ as no text editor. Anything else refuses before
    /// any lookup, press or key: a focused text editor, and a focus that did not read, because a
    /// reading that failed cannot show that no editor is open, and the header lookup alone ended a
    /// rename edit and committed its text on Logic 13. The Logic 13 strip group
    /// (`.passiveInsertionPoint`) reads as no editor and still reaches the press rung. No other
    /// channel may act either: MCU or a CGEvent key would hit the same open editor.
    ///
    /// `sendsNoKey`: a menu item or a selection write. When the region that had the focus is gone, by Cut or
    /// with its track, the Tracks area keeps the focus and has no element to name for it: the read fails with
    /// -25200 until something else takes the focus (measured on 13.0). A rename field opened in that state
    /// read as a text field at once, so no editor is open; the Tracks area is then given the focus as a group,
    /// which reads, and that reading decides.
    static func textEditorFocusedRefusal(
        runtime: AXLogicProElements.Runtime, operation: String = "track toggle", sendsNoKey: Bool = false,
        initialFocus: LogicKeyboardFocus? = nil
    ) -> RungRefusal? {
        var focus = initialFocus ?? readLogicKeyboardFocus(runtime: runtime)
        if sendsNoKey, focus == .unreadable(.focusedElement), tracksAreaHoldsTheFocusUnnamed(runtime) {
            _ = focusTracksArea(runtime)
            focus = readLogicKeyboardFocus(runtime: runtime)
        }
        let guardName: String
        let cause: String
        switch focus {
        case .noFocus, .notTextEditing, .passiveInsertionPoint:
            return nil
        case .textEditing(let role, let byInsertionPoint):
            guardName = role
            cause = byInsertionPoint
                ? "a text-editing surface with an insertion point is focused"
                : "an editable text field (role \(role)) is focused"
        case .unreadable(.appRoot):
            guardName = "app_root_unreadable"
            cause = "the Logic application root did not read, so no open text editor can be ruled out"
        case .unreadable(.focusedElement), .unreadable(.focusStatus):
            guardName = "focus_unreadable"
            cause = "Logic's focused element did not read, so no open text editor can be ruled out"
        case .unreadable(.role):
            guardName = "role_unreadable"
            cause = "the focused element's role did not read, so no open text editor can be ruled out"
        case .unreadable(.insertionPoint):
            guardName = "insertion_point_unreadable"
            cause = "the focused element's insertion point did not read, so no open text editor can be ruled out"
        }
        return RungRefusal(
            error: .unsafeFocusForSyntheticKey,
            hint: "refused the \(operation): \(cause). Nothing in the track header was read, pressed or "
                + "posted, so any editor and its pending text were left as they were.",
            extras: terminalNoHumanExtras([
                "focus_guard": guardName,
                "focus_guard_stage": "before_actuation",
                "fallback_unsafe": true,
            ])
        )
    }

    /// Leave a track-name field that holds no pending edit, so selection or a toggle can run after a click on
    /// a track name. Measured on Logic 13 (7801, ko-KR): a click or AXFocused on a header's name
    /// puts focus on an AXTextField that is the child of the name AXTextField, with its whole
    /// name selected; writing AXFocused on the Tracks group moves focus there, and AXPress on the
    /// mute checkbox does not flip it while that field is focused. The field is left only when
    /// it reads as unchanged: its value equals the committed name, the AXDescription of its parent
    /// name field. Any pending text, a field of another shape (the rename-menu editor sits
    /// directly under the header group) or an unreadable link keeps the refusal, so no editor with
    /// text to lose is ever left. The Tracks group is the first AXGroup above the header group,
    /// found by structure; no label is read. True only once the focus reads as no text editor.
    /// An empty search field is left the same way, to the Tracks area (`focusedEmptySearchField`).
    static func leaveUnchangedNameField(runtime: AXLogicProElements.Runtime) -> Bool {
        if let (app, row) = focusedUnchangedNameField(runtime: runtime) {
            return focusTracksGroup(above: row, app: app, runtime: runtime)
        }
        guard focusedEmptySearchField(runtime: runtime) != nil, focusTracksArea(runtime) != nil else { return false }
        return readLogicKeyboardFocus(runtime: runtime) == .notTextEditing
    }

    /// The focused element when it is a search field in which nothing is typed. Logic 13 opens a project shown with
    /// its Browser with the focus in the Browser's search field. Known by its subrole, never by a label: an
    /// AXTextField whose AXSubrole is AXSearchField (the Library's, ko-KR census of 2026-09-21), whose AXValue reads
    /// as an empty string. An unread value or any text keeps it an editor.
    static func focusedEmptySearchField(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let field: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
              AXHelpers.getRole(field, runtime: runtime.ax) == kAXTextFieldRole as String,
              AXHelpers.getAttribute(field, kAXSubroleAttribute, runtime: runtime.ax) as String? == kAXSearchFieldSubrole as String,
              let value = AXHelpers.getValue(field, runtime: runtime.ax) as? String, value.isEmpty
        else { return nil }
        return field
    }

    /// Whether the focus is in a track's name field in which nothing was typed: one click on a name puts it there.
    static func focusedUnchangedNameField(
        runtime: AXLogicProElements.Runtime
    ) -> (app: AXUIElement, row: AXUIElement)? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let field: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
              AXHelpers.getRole(field, runtime: runtime.ax) == kAXTextFieldRole as String,
              let value = AXHelpers.getValue(field, runtime: runtime.ax) as? String, !value.isEmpty,
              let name: AXUIElement = AXHelpers.getAttribute(field, kAXParentAttribute, runtime: runtime.ax),
              AXHelpers.getRole(name, runtime: runtime.ax) == kAXTextFieldRole as String,
              let committed = AXHelpers.getDescription(name, runtime: runtime.ax),
              committed.precomposedStringWithCanonicalMapping == value.precomposedStringWithCanonicalMapping,
              let row: AXUIElement = AXHelpers.getAttribute(name, kAXParentAttribute, runtime: runtime.ax),
              AXHelpers.getRole(row, runtime: runtime.ax) == kAXLayoutItemRole as String
        else { return nil }
        return (app, row)
    }

    /// The second AXGroup above a header row. A successful AXFocused write alone
    /// does not prove that Logic has moved keyboard focus.
    static func focusTracksGroup(above row: AXUIElement, app: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        var headerGroup: AXUIElement?
        var tracksGroup: AXUIElement?
        var current: AXUIElement? = AXHelpers.getAttribute(row, kAXParentAttribute, runtime: runtime.ax)
        for _ in 0..<12 {
            guard let element = current,
                  let role = AXHelpers.getRole(element, runtime: runtime.ax),
                  role != kAXWindowRole as String else { break }
            if role == kAXGroupRole as String {
                if headerGroup == nil { headerGroup = element } else { tracksGroup = element; break }
            }
            current = AXHelpers.getAttribute(element, kAXParentAttribute, runtime: runtime.ax)
        }
        guard let tracksGroup,
              AXHelpers.setAttribute(tracksGroup, kAXFocusedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
        else { return false }
        for _ in 0..<10 {
            if let landed: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
               CFEqual(landed, tracksGroup),
               readLogicKeyboardFocus(of: landed, runtime: runtime) == .notTextEditing {
                return true
            }
            usleep(60_000)
        }
        return false
    }

    /// #7 — refusal when the record-arm key override is present but invalid
    /// (unparseable keycode, unknown modifier token, or a bare no-modifier key).
    /// The key was never posted.
    static func armConfigInvalidRefusal(reason: String) -> RungRefusal {
        RungRefusal(
            error: .armKeyConfigInvalid,
            hint: "record-arm key configuration is invalid: \(reason). The key was not posted and "
                + "the invocation terminated without changing the configuration.",
            extras: terminalNoHumanExtras(["arm_key_config": "invalid"])
        )
    }

    /// #2042: Logic's own table names no key for the command, or names none this server can post.
    static func armKeyNotAssignedRefusal(tableRead: Bool) -> RungRefusal {
        RungRefusal(
            error: .armKeyConfigInvalid,
            hint: (tableRead
                ? "Logic has no key assigned to \"\(ArmKeyCommandSetup.commandName)\""
                : "the key Logic has assigned to \"\(ArmKeyCommandSetup.commandName)\" could not be read from its settings")
                + ", so no key was posted. system.setup_arm_key with consent assigns one; "
                + "\(armKeyCodeEnvVar) and \(armKeyModifiersEnvVar) name one that is assigned already.",
            extras: terminalNoHumanExtras(["arm_key_config": tableRead ? "unassigned" : "unreadable"])
        )
    }

    // Read only the name. A full TrackState also reads selection and AXHelp,
    // which can dismiss an inline editor before the selection guard runs.
    static func nameBeforeRename(_ header: AXUIElement, runtime: AXLogicProElements.Runtime) -> String? {
        AXHelpers.deadlineSearch {
            try? AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax).get()
        }
    }

    static func defaultRenameTrack(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        mouseRuntime: AXMouseHelper.Runtime = .production,
        processRuntime: ProcessUtils.Runtime = .production
    ) -> ChannelResult {
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.rename") }
        // ApprovedSessionRepair reads every peer name at the batch boundaries.
        // Between them verify the full physical order in one rail read per side.
        // Only renewEditorRow can replace a held row while the editor is focused.
        if let batch = ExactTrackNameAdapter.orderedBatch, let track = AXTrackBinding.current,
           params["expected_name"] != nil {
            guard batch.heldHeaders(for: track) != nil else {
                return .error(HonestContract.encodeStateC(error: .staleTargetReference,
                    hint: "The ordered rename rail changed before editing.", extras: ["write_attempted": false]))
            }
            let result = performRenameTrack(params: params, runtime: runtime, mouseRuntime: mouseRuntime,
                                            processRuntime: processRuntime)
            guard result.isSuccess else { return result }
            let changes = batch.changedPeers(for: track)
            if changes?.before.isEmpty == true { return result }
            var facts = decodedJSONObject(result.message) ?? [:]
            for key in ["state", "success", "verified", "reason", "error"] { facts.removeValue(forKey: key) }
            facts["safe_to_retry"] = false
            facts["changed_peers"] = changes?.before ?? []
            facts["peer_names_after"] = changes?.after ?? []
            facts["hint"] = changes == nil ? "Could not verify every peer after rename." : "Other track names changed."
            return .success(HonestContract.encodeStateB(
                reason: changes == nil ? .readbackUnavailable : .readbackMismatch, extras: facts))
        }
        let pair = TrackRailSession.selection?.pairing
        if runtime.usesMixerSelection, pair == nil, let index = params["index"].flatMap(Int.init) {
            guard let header = AXLogicProElements.findTrackHeader(at: index, runtime: runtime),
                  nameBeforeRename(header, runtime: runtime) == params["name"] else { return ControlSelection.unreadable(index) }
        }
        func names(afterEdit: Bool = false) -> [(header: AXUIElement, name: String?)]? {
            if let pair {
                let values = afterEdit ? ControlSelection.Pairing.headerNames(pair.rail, runtime: runtime,
                    within: 2_000_000, required: pair.names) : pair.names
                return pair.rail.headers.indices.map { (pair.rail.headers[$0], values[$0].isEmpty ? nil : values[$0]) }
            }
            guard let rail = TrackRailSession.fresh({ AXLogicProElements.getTrackHeaders(runtime: runtime) }),
                  case .success(let rows) = AXHelpers.childrenResult(rail, runtime: runtime.ax) else { return nil }
            return rows.map { ($0, try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: runtime.ax).get()) }
        }
        let before = AXHelpers.deadlineSearch { names() }
        let result: ChannelResult
        if let pair, !pair.owns(pair.index) ||
            AXTrackBinding.current.map({ !CFEqual($0.header, pair.rail.headers[pair.index]) }) == true {
            result = pair.changed(false)
        } else if let pair, let peers = pair.sharedPeers(pair.index) {
            result = pair.shared(peers, target: pair.index)
        } else {
            result = performRenameTrack(params: params, runtime: runtime, mouseRuntime: mouseRuntime, processRuntime: processRuntime)
        }
        var facts = decodedJSONObject(result.message) ?? [:]
        guard let index = params["index"].flatMap(Int.init), pair != nil || facts["write_attempted"] as? Bool != false
        else { return result }
        let after = AXHelpers.deadlineSearch { names(afterEdit: true) }
        var unread: [Int] = []
        var changed: [String] = [], observed: [String] = []
        var complete = false
        if let before, let after, before.count == after.count, before.indices.contains(index) {
            // A retained header can move while its editor opens. Compare
            // each peer to itself, never to the new occupant of its old row.
            let held = AXTrackBinding.current?.header ?? pair?.rail.headers[index]
            let target = held ?? before[index].header
            complete = held == nil || (before.contains { CFEqual($0.header, target) }
                && after.contains { CFEqual($0.header, target) })
            if pair != nil, after[index].name == nil || (channelResultIsVerified(result) && after[index].name != params["name"]) {
                complete = false
            }
            for i in before.indices where !CFEqual(before[i].header, target) {
                let j = held == nil || CFEqual(before[i].header, after[i].header)
                    ? i : after.firstIndex { CFEqual($0.header, before[i].header) }
                if pair != nil, before[i].name == nil || after[i].name == nil { unread.append(i); continue }
                guard let j, let old = before[i].name, let new = after[j].name else { complete = false; continue }
                if !old.utf8.elementsEqual(new.utf8) { changed.append(old); observed.append(new) }
            }
        }
        if let pair {
            // Restore a matching pre-rename group, never stale Mixer membership left by Undo.
            let group = pair.start.rows.count > 1 &&
                pair.start.rows.map { pair.names[$0] }.sorted() == pair.start.strips.map { pair.labels[$0] }.sorted()
            let intact = pair.sample(renamed: true)?.0 == pair.expected
            if !intact || facts["reason"] as? String == "selection_changed" || (group && !pair.restore(renamed: true)) {
                return mergingInventoryExtras(["rename_response": result.message, "changed_peers": changed,
                    "peer_names_after": observed, "name_audit_complete": complete && unread.isEmpty, "name_not_read": unread],
                    into: pair.changed(facts["write_attempted"] as? Bool ?? true, restoring: intact && group))
            }
            if complete, changed.isEmpty { return pair.reportUnreadNames(unread, result: result) }
        }
        guard !changed.isEmpty || (!complete && result.isSuccess) else { return result }
        facts["changed_peers"] = changed
        facts["peer_names_after"] = observed
        facts["safe_to_retry"] = false
        for key in ["state", "success", "verified", "reason", "error"] { facts.removeValue(forKey: key) }
        return .success(HonestContract.encodeStateB(
            reason: changed.isEmpty ? .readbackUnavailable : (pair == nil ? .readbackMismatch : .sharedChannel),
            extras: pair == nil ? facts : facts.merging(["success": false]) { _, new in new }))
    }

    private static func performRenameTrack(
        params: [String: String], runtime: AXLogicProElements.Runtime,
        mouseRuntime: AXMouseHelper.Runtime, processRuntime: ProcessUtils.Runtime
    ) -> ChannelResult {
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.rename") }
        // #968: the exact-local adapter is additive; the legacy scalar/menu route below
        // retains its existing behavior. Never retry an attempted exact write via a menu.
        if params["expected_name"] != nil {
            return exactRenameTrack(params: params, runtime: runtime,
                mouseRuntime: mouseRuntime, processRuntime: processRuntime)
        }
        guard let indexStr = params["index"], let index = Int(indexStr),
              let name = params["name"] else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "track.rename requires 'index' (Int) and 'name' (String)"
            ))
        }
        guard name.utf8.count <= TrackDispatcher.maxTrackNameUTF8Bytes else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "Track name exceeds \(TrackDispatcher.maxTrackNameUTF8Bytes) UTF-8 bytes",
                extras: ["write_attempted": false]
            ))
        }
        let baseExtras: [String: Any] = ["track": index, "requested": name]

        func observedTrackName() -> String? {
            AXLogicProElements.trackName(at: index, runtime: runtime)
        }

        func verifiedResult(via: String) -> ChannelResult? {
            guard let observed = observedTrackName(), observed.utf8.elementsEqual(name.utf8) else { return nil }
            return .success(HonestContract.encodeStateA(
                extras: baseExtras.merging([
                    "observed": observed,
                    "via": via,
                    "write_attempted": true,
                ]) { _, new in new }
            ))
        }

        let renameHeader = AXHelpers.deadlineSearch { AXLogicProElements.findTrackHeader(at: index, runtime: runtime) }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.rename") }
        guard let renameHeader else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Track at index \(index) not found",
                extras: baseExtras
            ))
        }

        // A newly created stack may still have every member selected. Even the
        // scalar command must use the retained window and application editor.
        let stack = AXHelpers.deadlineSearch { AXValueExtractors.extractTrackStackState(from: renameHeader, runtime: runtime.ax) }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.rename") }
        guard let isParent = stack.isStackHeader else {
            return .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "Cannot distinguish a stack parent from an ordinary track", extras: ["write_attempted": false]))
        }
        if isParent {
            return exactRenameTrack(params: params, runtime: runtime, mouseRuntime: mouseRuntime,
                                    processRuntime: processRuntime, scalarParent: renameHeader)
        }

        let before = nameBeforeRename(renameHeader, runtime: runtime)
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.rename") }
        if let currentName = before, currentName.utf8.elementsEqual(name.utf8) {
            return .success(HonestContract.encodeStateA(
                extras: baseExtras.merging([
                    "observed": currentName,
                    "via": "no-op",
                    "write_attempted": false,
                ]) { _, new in new }
            ))
        }

        // #1097: Logic renames every selected track. With rows [0, 1] selected, renaming track 0
        // to "LPM-KDUP 55348" renamed track 1 to "LPM-KDUP 55349" (Korean, 2026-10-04,
        // lpm-evidence/1029/probe-kc-ko.json). When the headers carry selection state and another
        // row is not read as unselected, the target is selected alone before anything is written,
        // under the rule the key rungs use; when that cannot be shown, nothing is renamed.
        // All-unread is still unknown, not a reason to bypass this multi-track guard.
        var attempted = false
        func interrupted() -> ChannelResult {
            guard attempted else { return trackLookupInterrupted("track.rename") }
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable,
                extras: ["track": index, "write_attempted": true, "safe_to_retry": false]))
        }
        let selectionStates = AXHelpers.deadlineSearch {
            AXLogicProElements.allTrackHeaders(runtime: runtime)
                .map { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) }
        }
        guard !AXHelpers.controlLookupStopped else { return interrupted() }
        if let pair = TrackRailSession.selection?.pairing {
            guard pair.owns(index) else { return pair.changed(false) }
        } else if !selectionStatesAreExclusive(selectionStates, index: index) ||
            (ControlSelection.pressedTrack != index && !ControlSelection.mixerTargets(index, runtime: runtime, allowAbsent: true)) {
            let hasSelectionMetadata = selectionStates.contains(where: { $0 != nil })
            if hasSelectionMetadata { _ = ProcessUtils.activateLogicPro(runtime: processRuntime) }
            guard hasSelectionMetadata, confirmExclusiveSelection(index: index, runtime: runtime,
                willWrite: { attempted = true }), ControlSelection.mixerTargets(index, runtime: runtime, allowAbsent: true) else {
                guard !AXHelpers.controlLookupStopped else { return interrupted() }
                let states = AXLogicProElements.allTrackHeaders(runtime: runtime)
                    .map { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) }
                return .error(HonestContract.encodeStateC(
                    error: .selectionNotExclusive,
                    hint: "track \(index) could not be made the only selected track, and Logic renames every "
                        + "selected track. Rename terminated before any name write.",
                    extras: baseExtras.merging([
                        "also_selected": states.enumerated().compactMap { $0.offset != index && $0.element == true ? $0.offset : nil },
                        "selection_unreadable": states.enumerated().compactMap { $0.offset != index && $0.element == nil ? $0.offset : nil },
                        "write_attempted": false,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                    ]) { _, new in new }
                ))
            }
        }

        let nameField = AXHelpers.deadlineSearch { AXLogicProElements.findTrackNameField(trackIndex: index, runtime: runtime) }
        guard !AXHelpers.controlLookupStopped else { return interrupted() }
        func exclusive() -> Bool {
            AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { false })) {
                guard !AXHelpers.controlLookupStopped, let live = ToggleSelection(runtime: runtime),
                      TrackRailSession.selection?.pairing?.owns(index) != false,
                      live.headers.indices.contains(index), CFEqual(live.headers[index], renameHeader) else { return false }
                return live.selected == live.headers.indices.map { $0 == index }
            }
        }
        func lostSelection(wrote: Bool) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: .selectionNotExclusive,
                hint: "The retained track is no longer the only selected track. Rename stopped.",
                extras: baseExtras.merging(["write_attempted": wrote]) { _, new in new }))
        }
        if let field = nameField {
            if let pair = TrackRailSession.selection?.pairing, !pair.owns(index) { return pair.changed(false) }
            attempted = true
            AXHelpers.performAction(field, kAXPressAction, runtime: runtime.ax)
            guard exclusive() else { return lostSelection(wrote: false) }
            AXHelpers.setAttribute(field, kAXValueAttribute, name as CFTypeRef, runtime: runtime.ax)
            AXHelpers.performAction(field, kAXConfirmAction, runtime: runtime.ax)
            usleep(50_000)
            if let verified = verifiedResult(via: "ax_set_value") {
                return verified
            }
        }

        // The menu route types the name as synthetic keys. Without PostEvent macOS discards them
        // and Logic is left with an open name editor this process cannot type into or escape, so
        // the route is refused before the menu is opened.
        guard !AXHelpers.controlLookupStopped else { return interrupted() }
        guard mouseRuntime.canPost() else {
            return .error(HonestContract.encodeStateC(
                error: .postEventDenied,
                hint: "The direct AX name write did not change track \(index)'s name, and the remaining "
                    + "route (Track > Rename Track, then typed keys) needs PostEvent, which this process "
                    + "does not have. The menu was not opened and no key was posted.",
                extras: baseExtras.merging([
                    "observed": observedTrackName() as Any? ?? NSNull(),
                    "write_attempted": false,
                    "events_posted": 0,
                    "safe_to_retry": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]) { _, new in new }
            ))
        }
        _ = ProcessUtils.activateLogicPro(runtime: processRuntime)
        if let cause = mouseRuntime.refusalBeforeMoving() {
            return .error(HonestContract.encodeStateC(
                error: .logicNotFrontmost,
                hint: "The name was not typed and no track was selected: \(cause).",
                extras: baseExtras.merging(["write_attempted": false, "events_posted": 0]) { _, new in new }
            ))
        }
        guard selectTrackForRename(index: index, runtime: runtime, willWrite: { attempted = true }) else {
            guard !AXHelpers.controlLookupStopped else { return interrupted() }
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "Failed to select track \(index) before rename",
                extras: baseExtras
            ))
        }
        raiseTrackWindowForRename(index: index, runtime: runtime)

        guard !AXHelpers.controlLookupStopped else { return interrupted() }
        guard exclusive() else { return lostSelection(wrote: nameField != nil) }
        let click = clickTrackMenu(
            AXLocalePolicy.renameTrackMenuItem.labels,
            runtime: runtime
        )
        guard click.isSuccess else {
            guard !AXHelpers.controlLookupStopped else { return interrupted() }
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Track > Rename Track menu item not found / not pressable",
                extras: baseExtras
            ))
        }

        usleep(150_000)
        let typing = typeRenameName(
            name,
            focus: { readLogicKeyboardFocus(runtime: runtime) },
            mouseRuntime: mouseRuntime,
            permittingPost: exclusive
        )
        if typing != .typed {
            return renameTypingFailure(typing, baseExtras: baseExtras, observed: observedTrackName())
        }
        usleep(150_000)

        if let verified = verifiedResult(via: "track_menu") {
            return verified
        }

        AXMouseHelper.pressEscape(runtime: mouseRuntime)
        usleep(50_000)
        let observed = observedTrackName()
        // A name that reads back, and reads back as something other than the request, is a
        // measured failure: Escape cancelled the editor and the track kept that name. It is
        // State C, never `success: true`. Only an unreadable name leaves the outcome unknown.
        guard let observed else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: baseExtras.merging([
                    "observed": NSNull(),
                    "via": "track_menu",
                    "write_attempted": true,
                    "safe_to_retry": false,
                ]) { _, new in new }
            ))
        }
        return .error(HonestContract.encodeStateC(
            error: .readbackMismatch,
            hint: "Track \(index) still reads \"\(observed)\" after the rename; the editor was cancelled.",
            extras: baseExtras.merging([
                "observed": observed,
                "via": "track_menu",
                "write_attempted": true,
                "safe_to_retry": true,
            ]) { _, new in new }
        ))
    }

    private static func exactRenameTrack(
        params: [String: String], runtime: AXLogicProElements.Runtime,
        mouseRuntime: AXMouseHelper.Runtime, processRuntime: ProcessUtils.Runtime, scalarParent: AXUIElement? = nil
    ) -> ChannelResult {
        let physical = AXTrackBinding.current
        let ordinaryAcquisition = scalarParent != nil || (physical != nil && AXTrackBinding.ordinaryRenameAcquisition)
        // A physical exact adapter may open the existing name editor only while
        // its original target is already exclusively selected. It never selects
        // another track; that compatibility acquisition remains scalar-only.
        var actualBefore: String?
        var attempted = false
        func refusal(_ hint: String) -> ChannelResult {
            if !attempted && AXHelpers.controlLookupStopped { return trackLookupInterrupted("track.rename") }
            Log.info("Exact rename refused: \(hint)", subsystem: "ax")
            let extras: [String: Any] = [
                "before": actualBefore as Any? ?? NSNull(),
                "write_attempted": attempted,
            ]
            if attempted {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable, extras: extras.merging(["hint": hint, "safe_to_retry": false]) { _, new in new }
                ))
            }
            return .error(HonestContract.encodeStateC(error: .staleTargetReference, hint: hint, extras: extras))
        }
        guard let indexString = params["index"], let index = Int(indexString), index >= 0,
              let desired = params["name"],
              TrackDispatcher.renameNameFailure(desired) == nil,
              let window = physical?.window ?? AXLogicProElements.mainWindow(runtime: runtime),
              let initialHeader = physical?.header ?? AXHelpers.deadlineSearch({ AXLogicProElements.findTrackHeader(at: index, runtime: runtime) }) else {
            return refusal("Exact rename requires an observed project and a held track name field")
        }
        var header: AXUIElement { physical?.header ?? initialHeader }
        guard let parent = AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax).isStackHeader else { return refusal("Stack disclosure unreadable") }
        let acquire = physical != nil || parent
        let expected: String
        let projectPath: String
        if let scalarParent {
            guard parent, CFEqual(header, scalarParent),
                  case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax),
                  case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
                  let url = URL(string: document), url.isFileURL else {
                return refusal("Stack parent identity or document unavailable")
            }
            expected = name
            projectPath = url.path
        } else {
            guard let name = params["expected_name"], let path = params["expected_project_path"] else {
                return refusal("Missing exact rename precondition")
            }
            expected = name
            projectPath = path
        }
        // Retain all peers, including tracks outside the stack. A collapsed
        // subtree would hide possible recipients of a multi-rename. Not when this request
        // has just made the target the only selected strip of the Mixer (LB-174): then no
        // hidden member is selected, and the answer says that they were not compared.
        let selectedAlone = ControlSelection.pressedTrack == index
        var hiddenMembers = false
        var peers: [(AXUIElement, String)] = []
        if parent {
            guard case .read(let rows) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime) else {
                return refusal("Stack membership unreadable")
            }
            for row in rows {
                let state = AXValueExtractors.extractTrackStackState(from: row, runtime: runtime.ax)
                guard state.isStackHeader == false || state.collapsed == false || (selectedAlone && state.collapsed == true),
                      case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: row, runtime: runtime.ax) else {
                    return refusal("Expand stacks so every member name can be verified")
                }
                hiddenMembers = hiddenMembers || state.collapsed == true
                peers.append((row, name))
            }
        }
        func nameField() -> AXUIElement? {
            guard !parent, let candidate = AXLogicProElements.trackNameField(in: header, runtime: runtime),
                  AXHelpers.getRole(candidate, runtime: runtime.ax) == kAXTextFieldRole as String else { return nil }
            // Logic may expose the header name as a noneditable numeric-zero label.
            // It cannot accept the direct String setter. Ordinary acquisition uses
            // the existing held-target menu/editor route instead, before any press
            // on that label. Exact adapters use the same editor only under their
            // original physical target's observed exclusive selection.
            if acquire,
               AXHelpers.isAttributeSettable(candidate, kAXValueAttribute as String, runtime: runtime.ax) == false,
               case .success(.some(let value)) = AXHelpers.getAttributeResult(
                candidate, kAXValueAttribute as String, runtime: runtime.ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
               value.doubleValue == 0 { return nil }
            return candidate
        }
        var field = AXHelpers.deadlineSearch { nameField() }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted("track.rename") }
        guard acquire || field != nil else { return refusal("Exact rename requires a held track name field") }
        let heldPID = acquire ? runtime.logicProPID() : nil
        let heldApp = acquire ? AXLogicProElements.appRoot(runtime: runtime) : nil

        func targetStillHeld(requiringExclusiveSelection: Bool = false) -> Bool {
            if let physical, let batch = ExactTrackNameAdapter.orderedBatch {
                guard !parent, physical.projectPath == projectPath,
                      let main = AXLogicProElements.mainWindow(runtime: runtime), CFEqual(main, window),
                      let position = batch.index(physical), position == index,
                      AXTrackBinding.corroboratedIndex.map({ $0 == position }) ?? true,
                      AXValueExtractors.extractTrackStackState(from: physical.header, runtime: runtime.ax).isStackHeader == false,
                      field.map({ held in nameField().map { CFEqual($0, held) } == true }) ?? true
                else { return false }
                return requiringExclusiveSelection ? batch.exclusive(physical) : batch.index(physical) == position
            }
            let position = physical?.currentIndex() ?? (physical == nil ? index : nil)
            guard ExactTrackNameAdapter.operationPermitted(),
                  let position,
                  AXTrackBinding.corroboratedIndex.map({ $0 == position }) ?? true,
                  let currentWindow = AXLogicProElements.mainWindow(runtime: runtime), CFEqual(currentWindow, window),
                  case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
                  let documentURL = URL(string: document), documentURL.isFileURL,
                  documentURL.host == nil || documentURL.host == "" || documentURL.host == "localhost",
                  documentURL.standardizedFileURL.path.utf8.elementsEqual(
                    URL(fileURLWithPath: projectPath).standardizedFileURL.path.utf8),
                  case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime),
                  headers.indices.contains(position), CFEqual(headers[position], header),
                  headers.filter({ CFEqual($0, header) }).count == 1 else { return false }
            if parent {
                guard headers.count == peers.count else { return false }
                for (offset, row) in headers.enumerated() {
                    guard CFEqual(row, peers[offset].0) else { return false }
                    let state = AXValueExtractors.extractTrackStackState(from: row, runtime: runtime.ax)
                    guard offset == position ? (state.collapsed == false || (selectedAlone && state.collapsed == true)) :
                        (state.isStackHeader == false || state.collapsed == false || (selectedAlone && state.collapsed == true))
                    else { return false }
                    if offset == position { continue }
                    guard case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: row, runtime: runtime.ax),
                          name.utf8.elementsEqual(peers[offset].1.utf8) else { return false }
                }
            }
            if let field, nameField().map({ CFEqual($0, field) }) != true { return false }
            // Do not actuate selection, or authorize renaming other selected/unread rows.
            if requiringExclusiveSelection {
                guard TrackRailSession.selection?.pairing?.owns(position) != false, headers.enumerated().allSatisfy({
                    AXValueExtractors.extractSelectedState($0.element, runtime: runtime.ax) == ($0.offset == position)
                }) else { return false }
                // Current trk_ continuity cannot distinguish an intentional duplicate or swap.
                // Expose that missing provider before actuation, not after creating the collision.
                for (row, other) in headers.enumerated() where physical == nil && row != position {
                    guard case .success(.some(let otherName)) = AXValueExtractors.extractTrackNameResult(
                        from: other, runtime: runtime.ax), !otherName.utf8.elementsEqual(desired.utf8) else { return false }
                }
            }
            return ExactTrackNameAdapter.operationPermitted()
        }
        func readHeldName() -> String? {
            guard targetStillHeld(),
                  case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax),
                  targetStillHeld() else { return nil }
            return name
        }
        actualBefore = readHeldName()
        guard let before = actualBefore, before.utf8.elementsEqual(expected.utf8) else {
            return refusal("Observed track name no longer matches the exact expected-before bytes")
        }
        if before.utf8.elementsEqual(desired.utf8) {
            // An open stack editor can expose a preview as the header name.
            guard !parent || readLogicKeyboardFocus(runtime: runtime).readsAsNoEditor else {
                return refusal("Cannot confirm a stack name while editor dismissal is unverified")
            }
            return .success(HonestContract.encodeStateA(extras: [
                "before": before, "observed": before, "via": "no-op", "write_attempted": false,
            ]))
        }
        if ordinaryAcquisition {
            guard let heldPID, runtime.logicProPID() == heldPID else {
                return refusal("Ordinary rename lost its original Logic process before acquisition")
            }
            if runtime.focusedApplicationPID() != heldPID || !processRuntime.logicIsFrontmost() {
                guard targetStillHeld(), let current = readHeldName(),
                      current.utf8.elementsEqual(expected.utf8) else {
                    return refusal("Ordinary rename lost its held target before activation")
                }
                // AX menu presses do not establish the system's focused application.
                // Reuse the legacy activation, but only actual ownership permits the menu.
                _ = ProcessUtils.activateLogicPro(runtime: processRuntime)
                guard runtime.logicProPID() == heldPID, runtime.focusedApplicationPID() == heldPID,
                      processRuntime.logicIsFrontmost(), targetStillHeld(),
                      let current = readHeldName(), current.utf8.elementsEqual(expected.utf8) else {
                    return refusal("Ordinary rename could not verify foreground acquisition of its held target")
                }
            }
        }
        var stackRail: AXUIElement?
        var previousFocus: ProjectFocus?
        if parent {
            guard readLogicKeyboardFocus(runtime: runtime).readsAsNoEditor,
                  let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: runtime),
                  let owner: AXUIElement = AXHelpers.getAttribute(header, kAXParentAttribute, runtime: runtime.ax),
                  CFEqual(owner, rail) else { return refusal("Stack rail or initial keyboard focus unavailable") }
            stackRail = rail
        }
        if ordinaryAcquisition, !targetStillHeld(requiringExclusiveSelection: true) {
            if let pair = TrackRailSession.selection?.pairing { return pair.changed(attempted) }
            guard let position = scalarParent == nil ? physical?.currentIndex() : index, targetStillHeld() else {
                return refusal("Ordinary rename lost its held target before selection")
            }
            func stillOwned() -> Bool {
                guard scalarParent != nil || physical?.currentIndex() == position,
                      let current = readHeldName(), current.utf8.elementsEqual(expected.utf8) else { return false }
                return true
            }
            let selected = confirmExclusiveSelection(index: position, runtime: runtime, heldHeader: header,
                permittingWrite: stillOwned, willWrite: { if !parent { attempted = true } })
            if !selected {
                // The generic Mixer rung requires an exclusive *starting* row.
                // Create Stack instead selects the new parent and its children.
                guard parent, ordinaryWindowIsFocused(), stillOwned(),
                      AXTrackStackSurface(runtime: runtime).select(rows: [position], permittingWrite: {
                          ordinaryWindowIsFocused() && stillOwned()
                      }),
                      targetStillHeld(requiringExclusiveSelection: true) else {
                    return refusal("Ordinary rename could not acquire exclusive held-track selection")
                }
            }
        }
        func ordinaryWindowIsFocused() -> Bool {
            // Every physically bound exact rename needs this pre-actuation
            // custody, including coupled requests that do not acquire selection.
            guard acquire else { return true }
            guard let heldApp, let heldPID, runtime.logicProPID() == heldPID,
                  runtime.focusedApplicationPID() == heldPID, processRuntime.logicIsFrontmost(),
                  let app = AXLogicProElements.appRoot(runtime: runtime), CFEqual(app, heldApp),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(
                    heldApp, kAXFocusedWindowAttribute, runtime: runtime.ax) else {
                Log.info("Physical exact rename refused window or keyboard custody before editor acquisition", subsystem: "ax")
                return false
            }
            return CFEqual(focusedWindow, window)
        }
        if ordinaryAcquisition, !ordinaryWindowIsFocused() {
            guard let heldApp, let heldPID, runtime.logicProPID() == heldPID,
                  runtime.focusedApplicationPID() == heldPID, processRuntime.logicIsFrontmost(),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(
                    heldApp, kAXFocusedWindowAttribute, runtime: runtime.ax), !CFEqual(focusedWindow, window),
                  case .notTextEditing = readLogicKeyboardFocus(runtime: runtime),
                  targetStillHeld(requiringExclusiveSelection: true),
                  let current = readHeldName(), current.utf8.elementsEqual(expected.utf8),
                  ExactTrackNameAdapter.coupledWritePermitted() else {
                return refusal("Ordinary rename could not acquire its original window without losing custody")
            }
            // Activation establishes the app, not this window. Raise only the
            // retained physical owner and require its observed focus, not an ack.
            attempted = true
            _ = AXHelpers.performAction(window, kAXRaiseAction, runtime: runtime.ax)
            guard ordinaryWindowIsFocused(), targetStillHeld(requiringExclusiveSelection: true),
                  let current = readHeldName(), current.utf8.elementsEqual(expected.utf8),
                  ExactTrackNameAdapter.coupledWritePermitted(), ordinaryWindowIsFocused() else {
                return refusal("Ordinary rename could not verify focus of its retained window")
            }
        }
        if acquire, field == nil { field = nameField() }
        if acquire, field == nil {
            // The legacy acquisition remains available, but its menu action is bound to the
            // retained track before actuation; never retry after an uncertain name write.
            let menu = clickTrackMenu(AXLocalePolicy.renameTrackMenuItem.labels, runtime: runtime,
                permittingWrite: {
                    guard ordinaryWindowIsFocused(), targetStillHeld(requiringExclusiveSelection: true),
                          let current = readHeldName(), current.utf8.elementsEqual(expected.utf8),
                          ExactTrackNameAdapter.coupledStripSelected(for: header) != false,
                          ordinaryWindowIsFocused() else { return false }
                    if parent {
                        guard let heldApp else { return false }
                        switch projectFocus(heldApp, runtime: runtime, target: window) {
                        case .element(let focus):
                            guard readLogicKeyboardFocus(of: focus, runtime: runtime).readsAsNoEditor else { return false }
                            previousFocus = .element(focus)
                        case .absent(let project): previousFocus = .absent(project)
                        case .missing, .failed: return false
                        }
                    } else { attempted = true }
                    return true
                })
            guard menu.isSuccess else { return refusal("Ordinary rename could not open its held name field") }
            if parent || ExactTrackNameAdapter.orderedBatch != nil, let heldApp {
                _ = ReadbackPoll.until(bound: parent ? 800_000 : 300_000, step: 8_000, confirm: false) {
                    guard ExactTrackNameAdapter.operationPermitted() else { return true }
                    guard let editor: AXUIElement = AXHelpers.getAttribute(heldApp, kAXFocusedUIElementAttribute, runtime: runtime.ax),
                          AXHelpers.getRole(editor, runtime: runtime.ax) == kAXTextFieldRole as String,
                          let value: String = AXHelpers.getAttribute(editor, kAXValueAttribute, runtime: runtime.ax)
                    else { return false }
                    return value.utf8.elementsEqual(expected.utf8)
                }
            } else { usleep(150_000) }
        }
        if acquire, field == nil { field = nameField() }
        if acquire, field == nil {
            // The existing menu route may focus an editor outside the header. Keep its
            // identity and owning window, not merely the fact that some text has focus.
            guard let heldApp, let heldPID,
                  let editor: AXUIElement = AXHelpers.getAttribute(
                    heldApp, kAXFocusedUIElementAttribute, runtime: runtime.ax),
                  let initialValue: String = AXHelpers.getAttribute(editor, kAXValueAttribute, runtime: runtime.ax),
                  initialValue.utf8.elementsEqual(expected.utf8) else {
                return refusal("Ordinary rename menu did not expose its observed name editor")
            }
            func stackEditorIsBound() -> Bool {
                guard let previousFocus else { return false }
                if case .element(let before) = previousFocus, CFEqual(before, editor) { return false }
                guard let stackRail,
                      AXHelpers.getRole(editor, runtime: runtime.ax) == kAXTextFieldRole as String,
                      let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: runtime),
                      CFEqual(rail, stackRail),
                      let owner: AXUIElement = AXHelpers.getAttribute(header, kAXParentAttribute, runtime: runtime.ax),
                      CFEqual(owner, rail),
                      let container: AXUIElement = AXHelpers.getAttribute(editor, kAXParentAttribute, runtime: runtime.ax)
                else { return false }
                return CFEqual(container, rail)
            }
            func editorIsHeld(allowOwnNamePreview: Bool = false) -> Bool {
                func unavailable(_ component: String) -> Bool {
                    Log.info("Ordinary rename editor custody unavailable: \(component)", subsystem: "ax")
                    return false
                }
                guard runtime.logicProPID() == heldPID else { return unavailable("logic_process") }
                guard runtime.focusedApplicationPID() == heldPID else { return unavailable("focused_process") }
                guard processRuntime.logicIsFrontmost() else { return unavailable("keyboard_owner") }
                guard let app = AXLogicProElements.appRoot(runtime: runtime), CFEqual(app, heldApp) else {
                    return unavailable("application")
                }
                guard
                      let focused: AXUIElement = AXHelpers.getAttribute(
                        app, kAXFocusedUIElementAttribute, runtime: runtime.ax), CFEqual(focused, editor) else {
                    return unavailable("focused_editor")
                }
                guard
                      let editorWindow: AXUIElement = AXHelpers.getAttribute(editor, kAXWindowAttribute, runtime: runtime.ax),
                      CFEqual(editorWindow, window) else { return unavailable("editor_window") }
                var targetHeld = targetStillHeld(requiringExclusiveSelection: true)
                var current = targetHeld ? readHeldName() : nil
                if current == nil, !allowOwnNamePreview, let physical, let batch = ExactTrackNameAdapter.orderedBatch {
                    if batch.index(physical) == nil, !batch.renewEditorRow(physical, expected: expected, editor: editor) {
                        return unavailable("original_target")
                    }
                    targetHeld = targetStillHeld(requiringExclusiveSelection: true)
                    if targetHeld { current = readHeldName() }
                }
                guard targetHeld else { return unavailable("original_target") }
                guard let current else { return unavailable("original_header_unreadable") }
                guard current.utf8.elementsEqual(expected.utf8)
                        || (allowOwnNamePreview && current.utf8.elementsEqual(desired.utf8)) else {
                    return unavailable("header_name_mismatch expected=\(String(reflecting: expected)) header=\(String(reflecting: current))")
                }
                if parent {
                    guard ordinaryWindowIsFocused(),
                          let owner: AXUIElement = AXHelpers.getAttribute(editor, kAXWindowAttribute, runtime: runtime.ax),
                          CFEqual(owner, window), targetStillHeld(requiringExclusiveSelection: true),
                          stackEditorIsBound() else { return false }
                }
                guard let finalFocus: AXUIElement = AXHelpers.getAttribute(
                        app, kAXFocusedUIElementAttribute, runtime: runtime.ax), CFEqual(finalFocus, editor) else {
                    return unavailable("final_editor_focus")
                }
                return ExactTrackNameAdapter.operationPermitted()
            }
            // The deadline ended the proof, not somebody else: close our own editor, or its
            // preview is kept as the name by the next click. Only this element, never a key.
            func cancelExpiredEdit() {
                guard !parent, AXHelpers.requestDeadlineReached,
                      let focused: AXUIElement = AXHelpers.getAttribute(heldApp, kAXFocusedUIElementAttribute, runtime: runtime.ax),
                      CFEqual(focused, editor) else { return }
                let cancelled = AXHelpers.performAction(editor, kAXCancelAction, runtime: runtime.ax)
                Log.info("Rename deadline passed with the name editor open: cancel_acknowledged=\(cancelled)", subsystem: "ax")
            }
            if AXHelpers.isAttributeSettable(editor, kAXValueAttribute as String, runtime: runtime.ax) == true {
                guard editorIsHeld() else {
                    return refusal("Ordinary rename lost initial editor custody before the value setter")
                }
                guard let value: String = AXHelpers.getAttribute(editor, kAXValueAttribute as String, runtime: runtime.ax),
                      value.utf8.elementsEqual(expected.utf8) else {
                    return refusal("Ordinary rename editor value changed before the value setter")
                }
                guard case .textEditing = readLogicKeyboardFocus(runtime: runtime) else {
                    return refusal("Ordinary rename lost text focus before the value setter")
                }
                guard ExactTrackNameAdapter.coupledMenuWritePermitted(ownedEditor: editor) else {
                    cancelExpiredEdit()
                    return refusal("Ordinary rename coupled footprint refused before the value setter")
                }
                guard editorIsHeld() else {
                    return refusal("Ordinary rename lost final editor custody before the value setter")
                }
                attempted = true
                // Use the actual String-valued editor, never the passive header label.
                // No typing fallback follows an attempted setter or lost ownership.
                // Logic can take the value and answer an error; the editor or the header says which.
                func valueArrived() -> Bool {
                    let shown: String? = AXHelpers.getAttribute(editor, kAXValueAttribute as String, runtime: runtime.ax)
                    return shown?.utf8.elementsEqual(desired.utf8) == true || readHeldName()?.utf8.elementsEqual(desired.utf8) == true
                }
                guard AXHelpers.setAttribute(editor, kAXValueAttribute as String, desired as CFTypeRef, runtime: runtime.ax)
                        || ReadbackPoll.until(bound: 300_000, step: 15_000, confirm: false, check: valueArrived) else {
                    return refusal("Ordinary rename editor did not take the value")
                }
                func committedSetterResult(via: String = "track_menu_ax_set_value_committed") -> ChannelResult {
                    // Logic can commit the String setter and close its editor itself.
                    // Never send Return into a different focus. Verify the original
                    // physical target and coupled footprint instead; an ack, preview,
                    // newer name or lost project/selection/gate cannot satisfy this.
                    func settledFocus() -> ProjectFocus? {
                        let reading = projectFocus(heldApp, runtime: runtime, target: window)
                        switch reading {
                        case .absent where parent: return reading
                        case .element(let element):
                            guard !CFEqual(element, editor),
                                  case .notTextEditing = readLogicKeyboardFocus(of: element, runtime: runtime)
                            else { return nil }
                            return reading
                        default: return nil
                        }
                    }
                    func stillSettled(_ before: ProjectFocus) -> Bool {
                        guard let after = settledFocus() else { return false }
                        switch (before, after) {
                        case let (.element(a), .element(b)), let (.absent(a), .absent(b)): return CFEqual(a, b)
                        default: return false
                        }
                    }
                    func committedName() -> String? {
                        guard physical != nil || parent,
                              runtime.logicProPID() == heldPID, runtime.focusedApplicationPID() == heldPID,
                              processRuntime.logicIsFrontmost(),
                              let currentApp = AXLogicProElements.appRoot(runtime: runtime), CFEqual(currentApp, heldApp),
                              let committedFocus = settledFocus(), !parent || ordinaryWindowIsFocused(),
                              targetStillHeld(requiringExclusiveSelection: true),
                              let after = readHeldName(), after.utf8.elementsEqual(desired.utf8),
                              ExactTrackNameAdapter.coupledWritePermitted(allowOwnPreview: true),
                              targetStillHeld(requiringExclusiveSelection: true),
                              let finalName = readHeldName(), finalName.utf8.elementsEqual(after.utf8),
                              stillSettled(committedFocus),
                              runtime.logicProPID() == heldPID, runtime.focusedApplicationPID() == heldPID,
                              processRuntime.logicIsFrontmost() else { return nil }
                        return finalName
                    }
                    guard let finalName = ControlSelection.Pairing.read(within: 1_000_000, committedName) else {
                        return refusal("Ordinary rename editor closed without a verified held-target commit")
                    }
                    return .success(HonestContract.encodeStateA(extras: [
                        "before": before, "observed": finalName, "via": via, "write_attempted": true,
                        "track_index": physical?.currentIndex() ?? index,
                    ].merging(hiddenMembers ? ["hidden_members_compared": false] : [:]) { old, _ in old }))
                }
                // The setter can also leave a pending edit. Refuse before Return
                // when the member names or selection changed under that preview.
                func refusePendingStackEdit() -> ChannelResult? {
                    guard parent, ordinaryWindowIsFocused(), runtime.logicProPID() == heldPID, runtime.focusedApplicationPID() == heldPID,
                          processRuntime.logicIsFrontmost(),
                          let focused: AXUIElement = AXHelpers.getAttribute(heldApp, kAXFocusedUIElementAttribute, runtime: runtime.ax),
                          CFEqual(focused, editor),
                          let owner: AXUIElement = AXHelpers.getAttribute(editor, kAXWindowAttribute, runtime: runtime.ax),
                          CFEqual(owner, window),
                          let value: String = AXHelpers.getAttribute(editor, kAXValueAttribute, runtime: runtime.ax),
                          value.utf8.elementsEqual(desired.utf8), stackEditorIsBound(),
                          let finalFocus: AXUIElement = AXHelpers.getAttribute(heldApp, kAXFocusedUIElementAttribute, runtime: runtime.ax),
                          CFEqual(finalFocus, editor) else { return nil }
                    // Only cancel the retained editor. Escape could hit a replacement focus.
                    let cancelled = AXHelpers.performAction(editor, kAXCancelAction, runtime: runtime.ax)
                    // An action acknowledgement alone cannot prove rollback.
                    return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: [
                        "hint": "Stack selection or names changed. Return was withheld and rollback is unverified.",
                        "before": before, "write_attempted": true, "return_sent": false,
                        "cancel_acknowledged": cancelled, "safe_to_retry": false,
                    ]))
                }
                if !editorIsHeld(allowOwnNamePreview: true) {
                    return refusePendingStackEdit() ?? committedSetterResult()
                }
                let editorValue: String? = AXHelpers.getAttribute(editor, kAXValueAttribute as String, runtime: runtime.ax)
                let editorFocus = readLogicKeyboardFocus(runtime: runtime)
                // The owned setter may close its editor during that value read,
                // after the earlier held-editor check. Verify the same original
                // target/footprint; never post Return into the replacement focus.
                // A passive strip focus (`.passiveInsertionPoint`) is not an editor either: the
                // editor closed, so verify the committed name; Return is never posted into it.
                if editorFocus.readsAsNoEditor,
                   editorValue == nil || editorValue?.utf8.elementsEqual(desired.utf8) == true {
                    return committedSetterResult()
                }
                guard let value = editorValue,
                      value.utf8.elementsEqual(desired.utf8),
                      case .textEditing = editorFocus,
                      ExactTrackNameAdapter.coupledMenuWritePermitted(allowOwnPreview: true, ownedEditor: editor),
                      editorIsHeld(allowOwnNamePreview: true) else {
                    cancelExpiredEdit()
                    return refusePendingStackEdit() ?? refusal("Editor custody changed before Return")
                }
                guard mouseRuntime.postKeyEvent(0x24) else {
                    return refusal("Rename Return was not acknowledged")
                }
                if parent { return committedSetterResult(via: "track_menu_ax_set_value") }
                // Closing the editor redraws the header: one look right after Return can find neither name (#1688, 13.0.1).
                guard let after = ControlSelection.Pairing.read(within: 1_000_000, {
                    guard targetStillHeld(requiringExclusiveSelection: true),
                          let name = readHeldName(), name.utf8.elementsEqual(desired.utf8) else { return nil as String? }
                    return name
                }) else {
                    return refusal("Ordinary rename editor value was attempted but its committed readback is unavailable")
                }
                return .success(HonestContract.encodeStateA(extras: [
                    "before": before, "observed": after, "via": "track_menu_ax_set_value", "write_attempted": true,
                    "track_index": physical?.currentIndex() ?? index,
                ]))
            }
            if parent { return refusal("Stack name editor does not expose a writable value") }
            // Opening the menu is a UI attempt, not ownership of a name preview.
            // The first name input must still match both original before names.
            var nameInputStarted = false
            let typing = typeRenameName(desired,
                focus: {
                    guard editorIsHeld() else { return .unreadable(.focusedElement) }
                    let reading = readLogicKeyboardFocus(runtime: runtime)
                    return editorIsHeld() ? reading : .unreadable(.focusedElement)
                },
                mouseRuntime: mouseRuntime,
                permittingPost: {
                    guard editorIsHeld(), case .textEditing = readLogicKeyboardFocus(runtime: runtime),
                          ExactTrackNameAdapter.coupledWritePermitted(allowOwnPreview: nameInputStarted, ownedEditor: editor),
                          editorIsHeld() else { return false }
                    nameInputStarted = true
                    attempted = true
                    return true
                })
            guard typing == .typed, targetStillHeld(requiringExclusiveSelection: true),
                  let after = readHeldName(), after.utf8.elementsEqual(desired.utf8) else {
                return refusal("Ordinary rename typing was attempted but its held-target readback is unavailable")
            }
            return .success(HonestContract.encodeStateA(extras: [
                "before": before, "observed": after, "via": "track_menu", "write_attempted": true,
                "track_index": physical?.currentIndex() ?? index,
            ]))
        }
        guard let field, ExactTrackNameAdapter.coupledWritePermitted(),
              targetStillHeld(requiringExclusiveSelection: true) else {
            return refusal("Held name field could not be opened")
        }
        attempted = true
        // Neither answer is consulted: the name read afterwards decides, and an editor the press opened is
        // confirmed below instead of being left open (#1991).
        Press.once(field, runtime: runtime.ax)
        // Opening the editor is not proof that its target or raw value survived.
        // This deciding live read precedes the setter, including the early no-op path above.
        let setterFocus = ExactTrackNameAdapter.captureCoupledWriteFocus(runtime: runtime)
        guard let boundaryName = readHeldName(), boundaryName.utf8.elementsEqual(expected.utf8),
              ExactTrackNameAdapter.coupledWritePermitted(ownedEditor: field),
              targetStillHeld(requiringExclusiveSelection: true),
              ExactTrackNameAdapter.coupledWriteFocusMatches(setterFocus, runtime: runtime) else { return refusal("Exact rename precondition changed before the setter") }
        actualBefore = boundaryName
        attempted = true
        guard AXHelpers.setAttribute(field, kAXValueAttribute, desired as CFTypeRef, runtime: runtime.ax) else {
            return refusal("Exact rename was attempted but its held-target readback is unavailable")
        }
        let confirmFocus = ExactTrackNameAdapter.captureCoupledWriteFocus(runtime: runtime)
        guard ExactTrackNameAdapter.coupledWritePermitted(allowOwnPreview: true, ownedEditor: field),
              targetStillHeld(requiringExclusiveSelection: true),
              ExactTrackNameAdapter.coupledWriteFocusMatches(confirmFocus, runtime: runtime) else {
            return refusal("Exact rename was attempted but its held-target readback is unavailable")
        }
        _ = AXHelpers.performAction(field, kAXConfirmAction, runtime: runtime.ax)
        guard let after = readHeldName(), after.utf8.elementsEqual(desired.utf8) else {
            return refusal("Exact rename was attempted but its held-target readback is unavailable")
        }
        return .success(HonestContract.encodeStateA(extras: [
            "before": boundaryName, "observed": after, "via": "ax_set_value", "write_attempted": true,
            "track_index": physical?.currentIndex() ?? index,
        ]))
    }

    /// How typing a name into Logic's rename field ended.
    enum RenameTypingOutcome: Equatable {
        /// Every code unit and the confirming Return were posted while a text field had the focus.
        case typed
        /// The rename field never read as focused: nothing was posted.
        case textFocusNotReached(LogicKeyboardFocus)
        /// The focus left the text field after `sentCodeUnits`: nothing after it was posted,
        /// neither the rest of the name nor Return.
        case textFocusLost(sentCodeUnits: Int, focus: LogicKeyboardFocus)
        /// Posting a code unit, or the confirming Return, failed after `sentCodeUnits` code units
        /// were posted: nothing after it was posted.
        case postFailed(sentCodeUnits: Int)
    }

    /// The menu item that opens the field, by its pinned row:
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Rename%20Track#value
    /// en: "Rename Track"
    ///
    /// Types `name` into the rename field Track > Rename Track opened, one code unit at a time,
    /// and only while Logic's keyboard focus reads as text editing (`readLogicKeyboardFocus`, the
    /// rule the key-command guard and the #1079 poll yield use).
    ///
    /// A synthetic key that reaches Logic outside a text field is a key command: measured on Logic
    /// 12.3.1 (German UI), a rename to "MCP Test" left the name at "MCP T", and the track came out
    /// soloed with the editor open, which is what `s` and `e` do as key commands. So the focus is
    /// read before every code
    /// unit and before Return, and anything other than `.textEditing` stops the typing there,
    /// unreadable included. Nothing is posted after the stop, not even Escape: with the field gone,
    /// Escape is a key command as well.
    static func typeRenameName(
        _ name: String,
        focus: () -> LogicKeyboardFocus,
        mouseRuntime: AXMouseHelper.Runtime,
        focusWaitAttempts: Int = 10,
        focusWaitMicros: useconds_t = 50_000,
        permittingPost: (() -> Bool)? = nil
    ) -> RenameTypingOutcome {
        func isTextEditing(_ reading: LogicKeyboardFocus) -> Bool {
            if case .textEditing = reading { return true }
            return false
        }

        // Only a readable "not text editing" is waited out: the field takes a moment to take the
        // focus after the menu item. A focus that cannot be read stops the rename at once, before
        // anything is posted (#1102: "If the focus is lost, or cannot be read, the rename stops
        // fail-closed"; #1103 review R2, F1: the wait retried an unreadable reading).
        var reading = focus()
        var attempt = 1
        // A passive strip focus is not the editor yet, exactly like an ordinary focus.
        while reading != .noFocus, reading.readsAsNoEditor,
              attempt < focusWaitAttempts {
            mouseRuntime.sleepMicros(focusWaitMicros)
            reading = focus()
            attempt += 1
        }
        guard isTextEditing(reading) else { return .textFocusNotReached(reading) }

        // `sent` counts posts that went through, not attempts (#1103 review R2): a post that
        // fails stops the typing and is reported as itself, not as focus loss.
        var sent = 0
        for codeUnit in name.utf16 {
            let now = focus()
            guard isTextEditing(now) else { return .textFocusLost(sentCodeUnits: sent, focus: now) }
            guard permittingPost?() ?? true,
                  mouseRuntime.postUnicodeScalar(codeUnit) else { return .postFailed(sentCodeUnits: sent) }
            sent += 1
            mouseRuntime.sleepMicros(12_000)
        }

        mouseRuntime.sleepMicros(50_000)
        let beforeReturn = focus()
        guard isTextEditing(beforeReturn) else {
            return .textFocusLost(sentCodeUnits: sent, focus: beforeReturn)
        }
        // The confirming Return is a post like the others: one that fails is not a typed name
        // (#1103 review R2, F2).
        guard permittingPost?() ?? true,
              mouseRuntime.postKeyEvent(0x24) else { return .postFailed(sentCodeUnits: sent) }
        return .typed
    }

    /// The State C a rename answers when its typing stopped for focus. Never State A: the name was
    /// not confirmed, and a field left open or a partial name is a write nobody can vouch for.
    static func renameTypingFailure(
        _ outcome: RenameTypingOutcome,
        baseExtras: [String: Any],
        observed: String?
    ) -> ChannelResult {
        func describe(_ reading: LogicKeyboardFocus) -> String {
            switch reading {
            case .textEditing(let role, _): return role
            case .noFocus: return "none"
            case .notTextEditing: return "not_text_editing"
            case .passiveInsertionPoint(let role): return "passive_insertion_point_\(role)"
            case .unreadable(let stage): return "unreadable_\(stage)"
            }
        }

        let precondition: String
        let hint: String
        let sent: Int
        let reading: LogicKeyboardFocus?
        var error = HonestContract.FailureError.unsafeFocusForSyntheticKey
        switch outcome {
        case .typed:
            return .error(HonestContract.encodeStateC(
                error: .unsafeFocusForSyntheticKey,
                hint: "track.rename: a completed typing was reported as a focus failure",
                extras: baseExtras
            ))
        case .textFocusNotReached(let focus):
            precondition = "text_focus_not_reached"
            sent = 0
            reading = focus
            hint = "track.rename terminated after the bounded focus wait because the rename field "
                + "did not take Logic's keyboard focus; no character, Return or Escape was posted."
        case .textFocusLost(let count, let focus):
            precondition = "text_focus_lost"
            sent = count
            reading = focus
            hint = "Logic's keyboard focus left the rename field after \(count) code unit(s) — "
                + "typing stopped and no Return or Escape was posted, so the rest of the name did "
                + "not reach Logic as key commands. The field may still be open; `observed` is the "
                + "name read afterwards."
        case .postFailed(let count):
            precondition = "key_post_failed"
            sent = count
            reading = nil
            error = .axWriteFailed
            hint = "posting a key to Logic failed after \(count) code unit(s) — typing stopped and no "
                + "Return or Escape was posted. The field may still be open; `observed` is the name "
                + "read afterwards."
        }
        return .error(HonestContract.encodeStateC(
            error: error,
            hint: hint,
            extras: baseExtras.merging([
                "via": "track_menu",
                "precondition": precondition,
                "sent_code_units": sent,
                "keyboard_focus": reading.map(describe) as Any? ?? NSNull(),
                "observed": observed as Any? ?? NSNull(),
                "write_attempted": sent > 0,
                "safe_to_retry": false,
                "automatic_focus_attempts_exhausted": precondition == "text_focus_not_reached",
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]) { _, new in new }
        ))
    }

    private static func raiseTrackWindowForRename(
        index: Int,
        runtime: AXLogicProElements.Runtime = .production
    ) {
        guard let header = AXLogicProElements.findTrackHeader(at: index, runtime: runtime),
              let window: AXUIElement = AXHelpers.getAttribute(header, kAXWindowAttribute, runtime: runtime.ax)
        else {
            return
        }
        _ = AXHelpers.performAction(window, kAXRaiseAction, runtime: runtime.ax)
        usleep(50_000)
    }

    private static func selectTrackForRename(
        index: Int,
        runtime: AXLogicProElements.Runtime,
        willWrite: @escaping () -> Void
    ) -> Bool {
        if let pair = TrackRailSession.selection?.pairing { return pair.owns(index) }
        let initialHeaders = AXLogicProElements.allTrackHeaders(runtime: runtime)
        guard index >= 0 && index < initialHeaders.count else { return false }
        if AXValueExtractors.extractSelectedState(initialHeaders[index], runtime: runtime.ax) == true {
            return true
        }

        guard AXLogicProElements.selectTrackViaAX(at: index, runtime: runtime, willWrite: willWrite) else {
            return false
        }

        var sawSelectionMetadata = false
        for attempt in 0..<6 {
            let headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
            guard index < headers.count else { return false }

            let selectionStates = headers.map { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) }
            if selectionStates.contains(where: { $0 != nil }) {
                sawSelectionMetadata = true
            }
            if selectionStates[index] == true {
                return true
            }
            if attempt < 5 {
                usleep(100_000)
            }
        }
        return !sawSelectionMetadata
    }

    enum TrackSelectionVerification: Equatable {
        case verified
        case selectionMetadataUnavailable
        case mismatch(selectedIndex: Int?)
        /// #1097: the target reads selected, and `alsoSelected` read selected too or `unreadable`
        /// did not read. A write that acts on the selection could act on those rows as well.
        case notExclusive(alsoSelected: [Int], unreadable: [Int])
        case trackDisappeared
    }

    /// Verified only when `selectionIsExclusive` holds: the target, and only the target, reads
    /// selected, the rule the keyboard mute/solo/arm rungs already require before their key (#1097).
    /// Before, a target selected alongside another row was verified: after the CGEvent rung's
    /// Option-Command-S, Logic added the next AX selection to the one it had, select index 0 read
    /// rows [0, 1] while answering State A, and a rename of track 0 then renamed track 1 as well
    /// (Korean, 2026-10-04, lpm-evidence/1029/probe-kc-ko.json). The rows are read up to six
    /// times, 100 ms apart, so a deselection Logic publishes late is waited for.
    static func verifyTrackSelection(
        index: Int,
        runtime: AXLogicProElements.Runtime,
        retained: AXUIElement? = nil
    ) async -> TrackSelectionVerification {
        var sawSelectionMetadata = false
        var targetSelected = false
        var alsoSelected: [Int] = []
        var unreadable: [Int] = []

        // Every poll reads the rail as discovery finds it now, once, and decides from that one
        // read; when the caller holds the target header, the row must still be that element.
        for attempt in 0..<6 {
            let headers = TrackRailSession.fresh { AXLogicProElements.allTrackHeaders(runtime: runtime) }
            guard index >= 0 && index < headers.count else {
                return .trackDisappeared
            }
            let isRetainedTarget = retained.map { CFEqual($0, headers[index]) } ?? true

            let states = headers.map { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) }
            if states.contains(where: { $0 != nil }) {
                sawSelectionMetadata = true
            }
            if isRetainedTarget, selectionStatesAreExclusive(states, index: index) {
                return .verified
            }
            targetSelected = isRetainedTarget && states[index] == true
            alsoSelected = states.enumerated().compactMap { $0.offset != index && $0.element == true ? $0.offset : nil }
            unreadable = states.enumerated().compactMap { $0.offset != index && $0.element == nil ? $0.offset : nil }

            if attempt < 5 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }

        guard sawSelectionMetadata else {
            return .selectionMetadataUnavailable
        }
        if targetSelected {
            return .notExclusive(alsoSelected: alsoSelected, unreadable: unreadable)
        }

        let headers = TrackRailSession.fresh { AXLogicProElements.allTrackHeaders(runtime: runtime) }
        let finalStates = headers.map { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) }
        guard let selectedIndex = finalStates.firstIndex(of: true),
              selectionStatesAreExclusive(finalStates, index: selectedIndex) else {
            return .mismatch(selectedIndex: nil)
        }
        return .mismatch(selectedIndex: selectedIndex)
    }

    /// The title `clickTrackMenu` reports it actually pressed, or nil when it did not say.
    ///
    /// The receipt names the spelling Logic rendered, not the one the caller asked for, which is
    /// the only way a reader can tell WHICH language the menu was in.
    private static func clickedTitle(from result: ChannelResult) -> String? { menuReceipt(result, "menu_clicked") }

    private static func menuReceipt(_ result: ChannelResult, _ key: String) -> String? {
        let parsed = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8)))
        return (parsed as? [String: String])?[key]
    }

    // MARK: - Track Creation via Menu

    /// The menu leaf, as a LabelSet rather than a Korean string and an English one.
    ///
    /// `(korean:, english:)` tried the Korean spelling and fell back to the English, which is two
    /// of the ten languages Logic ships: on a German, Spanish, French, Italian, Portuguese or
    /// Chinese Logic neither matched and the operation answered `Cannot find menu item` about a
    /// menu that was there. That is #883.
    static func createTrackViaMenu(
        item: AXLocalePolicy.LabelSet,
        expectedTrackType: TrackType,
        // Retained for channel-runtime compatibility. The create route no
        // longer invokes this unchecked keyboard fallback.
        confirmDialog: @escaping @Sendable () -> Void = { sendReturnKey() },
        runtime: AXLogicProElements.Runtime = .production,
        // #538: total post-menu reconcile passes budgeted for the mandatory
        // New Track sheet, including the first. Tests override the delay to
        // 0 to stay fast; production keeps a real gap so a delayed AX publish
        // has time to land.
        dialogPollAttempts: Int = 5,
        dialogPollDelayNanoseconds: UInt64 = 200_000_000,
        // The pre-write rail read gets its own budget, because it answers a different question
        // than the New Track sheet poll does and failing it costs the whole verdict. Tests set it
        // to 1 to keep a single attempt.
        railReadAttempts: Int = 5,
        // #883: polls after dismissing an owned New Track sheet on the give-up path, spaced by
        // `dialogPollDelayNanoseconds`.
        newTrackSheetCleanupAttempts: Int = 10
    ) async -> ChannelResult {
        guard AXLogicProElements.mainWindow(runtime: runtime) != nil else {
            return .error("No document open for track creation")
        }

        // #348: clear a stray blocking modal BEFORE driving the Track menu — a
        // single-OK top-level alert (audio-interface warning on fresh-document /
        // first-track creation) otherwise wedges the create. Scoped with
        // `clearMandatoryNewTrack: false` so preflight NEVER clicks "Create": the
        // classifier-bound post-menu reconciliation below owns that, and doing
        // both would double-create. Acknowledges alerts + escapes stray
        // menus only; a no-op AX read when nothing is blocking.
        let reconcileOutcome = await reconcilePreflight(clearMandatoryNewTrack: false, runtime: runtime)

        // A mutation witness needs the same status-preserving rail read as the
        // delete path. The historic flattening enumerator turns a failed
        // pre-write read into `[]`, which makes tracks that were already there
        // look like the result of this menu click.
        // A rail read that failed ONCE is not evidence about the rail. Measured 2026-09-15 on a
        // just-created project: this read came back nil, and because `beforeTracks == nil` forces
        // State B `retry_exhausted` no matter what happens afterwards, `create_audio`,
        // `create_instrument` and `delete` all reported an unverified write for a track that had
        // demonstrably appeared or gone. The window and its header rail need a moment to publish
        // after a document opens; one attempt catches that moment only by luck.
        var arrangeWindow = AXLogicProElements.arrangeWindowRead(runtime: runtime)
        var beforeTracks = observedTrackStates(in: arrangeWindow, runtime: runtime)
        if beforeTracks == nil {
            for _ in 1..<max(railReadAttempts, 1) {
                try? await Task.sleep(nanoseconds: dialogPollDelayNanoseconds)
                arrangeWindow = AXLogicProElements.arrangeWindowRead(runtime: runtime)
                beforeTracks = observedTrackStates(in: arrangeWindow, runtime: runtime)
                if beforeTracks != nil { break }
            }
        }

        // #883: a New Track sheet seen after the menu press is this operation's own only when the
        // complete preflight read saw no sheet before it. Anything else might be a sheet somebody
        // else raised, and the give-up path must not dismiss that.
        let newTrackSheetIsOwned = reconcileOutcome.modalObservationIsComplete
            && !kindIsSheetShaped(reconcileOutcome.kind)

        if expectedTrackType == .drummer && !newTrackSheetIsOwned {
            return .error(HonestContract.encodeStateC(error: .unsupportedState, hint: "Cannot establish New Track sheet ownership."))
        }

        // RAISE THE WINDOW THIS OPERATION ALREADY RESOLVED, before driving the menu.
        //
        // Logic's Track menu acts on the front window, and this code resolved the arrange window
        // for its READS while clicking the menu without raising it. Measured 2026-09-15 on a
        // disposable project: with only the arrange window open, `create_audio` answers State A and
        // the count rises; after `navigate.create_marker` opens the Marker List the same call
        // answers State B and the count does not move AT ALL; raising the arrange window by name
        // makes it land again. The qualification sweep drives operations sorted by id, so every
        // `navigate.*` runs before every `tracks.*` — which is why a track create that works when
        // driven alone fails inside a sweep, and why seventy read-only operations beforehand change
        // nothing. Traffic was never the cause; a window in front was.
        //
        // This raises a window the operation has already identified as its target, not an arbitrary
        // one, and only on the path that is about to act on that window.
        if case .found(let window) = arrangeWindow {
            _ = AXHelpers.performAction(window, kAXRaiseAction as String, runtime: runtime.ax)
        }

        // Every spelling the policy knows, in one pass. The old shape tried Korean and then
        // English, which made the operation's reach the size of that pair rather than the size of
        // the LabelSet -- and a LabelSet that learns a language could not reach this call site.
        let result = clickTrackMenu(item.labels, runtime: runtime)
        guard result.isSuccess else { return result }
        let menuClickedTitle = Self.clickedTitle(from: result) ?? item.canonical

        // Logic may publish a mandatory New Track dialog after the menu click.
        // Reconcile it through the classifier-bound AX Create element; Return
        // would actuate whichever default control happens to be focused and was
        // never read as this operation's target.
        try? await Task.sleep(nanoseconds: 400_000_000)
        var dialogReconcileOutcome = await reconcileAfterMutation(
            isDeleteContext: false,
            requireDrummer: expectedTrackType == .drummer,
            runtime: runtime,
            witnessAttempts: 1,
            witnessDelayNanoseconds: 0
        )
        // #538 BLOCKER: `reconcileAfterMutation` can classify the sheet from its
        // AXDescription before the sheet's Create control is published in the
        // tree — the executor then no-ops (`createButton == nil`,
        // `actionAttempted == false`) and this single pass presses nothing. The
        // mandatory sheet's only exit is Create, so stopping here after one
        // description-only pass leaves Logic wedged on it. Poll again, mirroring
        // `observeProjectCreationOutcome`'s `mandatoryTrackCreateActionAttempted`
        // latch: keep re-reconciling ONLY while no pass has yet issued the press
        // AND the sheet is still classified `.mandatoryNewTrack`, and stop the
        // instant one pass does — so a later-published Create control is
        // pressed exactly once, never twice.
        if !dialogReconcileOutcome.actionAttempted {
            let extraAttempts = max(0, dialogPollAttempts - 1)
            for _ in 0..<extraAttempts {
                guard dialogReconcileOutcome.kind == .mandatoryNewTrack
                    || (expectedTrackType == .drummer && dialogReconcileOutcome.kind == .none) else { break }
                try? await Task.sleep(nanoseconds: dialogPollDelayNanoseconds)
                dialogReconcileOutcome = await reconcileAfterMutation(
                    isDeleteContext: false,
                    requireDrummer: expectedTrackType == .drummer,
                    runtime: runtime,
                    witnessAttempts: 1,
                    witnessDelayNanoseconds: 0
                )
                if dialogReconcileOutcome.actionAttempted { break }
            }
        }
        let dialogConfirmationAttempted = dialogReconcileOutcome.actionAttempted
        let verificationReconcileOutcome = dialogReconcileOutcome.kind == .none
            && dialogReconcileOutcome.modalObservationIsComplete
            ? reconcileOutcome
            : dialogReconcileOutcome
        if expectedTrackType == .drummer, !dialogConfirmationAttempted,
           dialogReconcileOutcome.kind == .mandatoryNewTrack {
            let cleanup = await dismissOwnedNewTrackSheet(
                runtime: runtime, observationAttempts: newTrackSheetCleanupAttempts,
                observationDelayNanoseconds: dialogPollDelayNanoseconds)
            return .error(HonestContract.encodeStateC(
                error: .unsupportedState, hint: "Could not confirm the Drummer choice.",
                extras: ["new_track_sheet_cleanup": cleanup.envelopeValue, "write_attempted": false]))
        }

        return await verifyTrackCreation(
            title: menuClickedTitle,
            pressRefusal: Self.menuReceipt(result, "ax_status"),
            expectedTrackType: expectedTrackType,
            beforeTracks: beforeTracks,
            arrangeWindow: arrangeWindow,
            dialogConfirmationAttempted: dialogConfirmationAttempted,
            reconcileOutcome: verificationReconcileOutcome,
            newTrackSheetIsOwned: newTrackSheetIsOwned,
            newTrackSheetCleanupAttempts: newTrackSheetCleanupAttempts,
            newTrackSheetCleanupDelayNanoseconds: dialogPollDelayNanoseconds,
            runtime: runtime
        )
    }

    /// Legacy keyboard fallback retained for injected runtime compatibility.
    /// Track creation deliberately does not call it: Return has no AX-bound
    /// target and can activate an unrelated default button.
    static func sendReturnKey() {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let returnVK: CGKeyCode = 0x24
        guard let down = LayoutKeyResolver.keyEvent(source: src, usKeyCode: returnVK, keyDown: true),
              let up = LayoutKeyResolver.keyEvent(source: src, usKeyCode: returnVK, keyDown: false) else { return }
        _ = InputGuard.production.postingKey {
            down.post(tap: .cghidEventTap)
            usleep(20_000)
            up.post(tap: .cghidEventTap)
            return true
        }
    }

    // A duplicate has no requested type and never uses region evidence.
    static func newTrackType(
        strip: AXLogicProElements.StripReading, requested: TrackType?, rowRegions: [RegionInfo]?
    ) -> (type: TrackType, mismatch: Bool) {
        switch strip {
        case .type(let type):
            return (type, requested.map { $0 != type } ?? false)
        case .instrumentFamily where requested == .softwareInstrument && rowRegions?.isEmpty == true:
            return (.softwareInstrument, false)
        case .instrumentFamily where requested == .drummer && rowRegions?.count == 1:
            // Logic 13.0.1 (2026-12-29) names the first region after its player: "Drummer - Pop Rock", "Bass Player - …".
            // Its help names the kind first and ends with "convert to a MIDI region", so the first kind counts.
            guard let region = rowRegions?.first, let help = region.rawHelp else { return (.unknown, false) }
            func place(_ kind: AXLocalePolicy.LabelSet) -> String.Index? {
                kind.labels.compactMap { help.range(of: $0, options: [.caseInsensitive])?.lowerBound }.min()
            }
            guard let player = place(AXLocalePolicy.regionKindDrummer),
                  [AXLocalePolicy.regionKindMidi, AXLocalePolicy.regionKindAudio].allSatisfy({ other in
                      place(other).map { player < $0 } ?? true
                  }) else { return (.unknown, false) }
            let name = region.name.components(separatedBy: " - ").first
            return (AXLocalePolicy.trackTypeDrummer.matches(name, mode: .exact) ? .drummer : .unknown, false)
        default:
            return (.unknown, false)
        }
    }

    private static func verifyTrackCreation(
        title: String,
        pressRefusal: String?,
        expectedTrackType: TrackType,
        beforeTracks: [TrackState]?,
        arrangeWindow: AXLogicProElements.ArrangeWindowRead,
        dialogConfirmationAttempted: Bool,
        reconcileOutcome: ModalReconcileOutcome,
        newTrackSheetIsOwned: Bool,
        newTrackSheetCleanupAttempts: Int,
        newTrackSheetCleanupDelayNanoseconds: UInt64,
        runtime: AXLogicProElements.Runtime
    ) async -> ChannelResult {
        let beforeCount = beforeTracks?.count
        var lastObservedCount: Int?

        var extras: [String: Any] = [
            "menu_clicked": title,
            "track_count_before": beforeCount ?? NSNull(),
            "requested_delta": 1,
            "requested_track_type": expectedTrackType.rawValue,
            "type_verified": false,
            "dialog_confirmation_attempted": dialogConfirmationAttempted,
            "verification_source": "track_count_delta"
        ]
        if let pressRefusal { extras["ax_status"] = pressRefusal }
        // #348: note any pre-create reconciliation (alert acknowledged / stray
        // menu escaped). No-op when nothing was blocking, so the clean create
        // path stays byte-identical.
        mergeReconcileExtras(
            &extras,
            kind: reconcileOutcome.kind,
            action: attemptedReconcileActionLabel(reconcileOutcome),
            newTrackAutoConfirmed: reconcileOutcome.kind == .mandatoryNewTrack && reconcileOutcome.actionAccepted,
            witnessSummary: reconcileOutcome.witnessSummary,
            refusal: reconcileOutcome.refusal,
            actionFailure: reconcileOutcome.actionFailure,
            unreadableReason: reconcileOutcome.unreadableReason,
            sheetScanFailureDetail: reconcileOutcome.sheetScanFailureDetail
        )

        var lastModal = reconcileOutcome
        // #538 BLOCKER: a single clean+increased poll is not settled absence.
        // After Create, Logic rebuilds — the bound sheet invalidates
        // (`.gone`), `AXChildren` can read back a successful `[]` for one
        // poll, and a replacement New Track sheet can attach on the very next
        // read. Mirror the delete path's requirement of two CONSECUTIVE clean
        // observations (`deletionCleanObservationStreakIsSettled`) instead of
        // certifying State A off attempt 0 alone.
        var consecutiveCleanIncreasedObservations = 0
        var lookedAgainForRegion = false
        for attempt in 0..<4 {
            let currentTracks = observedTrackStates(in: arrangeWindow, runtime: runtime)
            let currentCount = currentTracks?.count
            // An earlier unchanged rail cannot stand in for an unreadable final poll.
            lastObservedCount = currentCount
            let modal = observeModalAfterMutation(
                isDeleteContext: false,
                arrangeWindow: arrangeWindow,
                runtime: runtime
            )
            lastModal = modal
            let countIncreased = beforeTracks.map { before in
                currentTracks.map { $0.count == before.count + 1 } ?? false
            } ?? false
            let settledClean = deletionModalObservationIsSettledClean(
                modal,
                arrangeWindowWasRead: {
                    if case .found = arrangeWindow { return true }
                    return false
                }()
            )
            if countIncreased, settledClean {
                consecutiveCleanIncreasedObservations += 1
            } else {
                consecutiveCleanIncreasedObservations = 0
            }
            if let beforeTracks,
               let currentTracks,
               deletionCountCanCertifyStateA(
                   observedTrackCountDecreased: countIncreased,
                   settledCleanModalObservation: deletionCleanObservationStreakIsSettled(
                       consecutiveCleanIncreasedObservations
                   )
               ) {
                var merged = extras.merging([
                    "track_count_after": currentTracks.count,
                    "observed_delta": currentTracks.count - beforeTracks.count
                ]) { _, new in new }
                if let observedTrack = observedCreatedTrack(before: beforeTracks, after: currentTracks) {
                    merged["observed_track_index"] = observedTrack.id
                    // `extractTrackName` returns the literal placeholder "Untitled"
                    // with `liveIdentityBacked == false` when no title/description/
                    // text-field name was actually readable. Publishing that literal
                    // as `observed_track_name` would claim the header named itself
                    // when nothing was read. Only a live-identity-backed name is an
                    // observed effect.
                    if observedTrack.liveIdentityBacked {
                        merged["observed_track_name"] = observedTrack.name
                    }
                    // #766 — the header aggregate cannot tell the types apart, so it answers
                    // `unknown`; the inspector channel strip CAN, for two of them. The strip is
                    // the one the inspector rebuilt for the track just created, which is the
                    // selected one, so this costs no selection change — and it is only consulted
                    // when the name it has to agree with was actually read, because the
                    // placeholder "Untitled" would match whatever strip happened to carry it.
                    // The strip is identified by NAME, so a name shared by more than one track
                    // cannot identify anything: the inspector shows one strip at a time, so
                    // "exactly one strip carries this name" is trivially true even when the strip
                    // belongs to the OTHER track of that name. Counting strips does not close this
                    // — counting TRACKS does, and the caller is the only place that can. Found by
                    // review 2026-09-09, which pointed out that the strip-side check was answering
                    // a different question than the one the hazard asks.
                    let nameIsUnique = currentTracks.filter { $0.name == observedTrack.name }.count == 1
                    let stripReading = (observedTrack.liveIdentityBacked && nameIsUnique)
                        // #866 — THE CALLER'S RUNTIME. This read defaulted to `.production` while
                        // every other AX read on this path went through the injected one, so a test
                        // that built a complete fake tree still had its verdict decided by the real
                        // Logic inspector. It produced a false GREEN in the ship gate, not a false
                        // red: the same test passed the full suite half an hour before it started
                        // failing, with no change to anything it touches — what differed was which
                        // track the live session had selected. CI never saw it because CI has no
                        // Logic, so the read finds nothing there and falls through to the header.
                        ? AXLogicProElements.inspectorStripReading(
                            expectedName: observedTrack.name, runtime: runtime
                          )
                        : .undetermined
                    // A generated region was there with the header every time (13.0.1); one more look
                    // half a second later before an empty row counts as evidence.
                    if stripReading == .instrumentFamily, expectedTrackType == .softwareInstrument,
                       !lookedAgainForRegion, attempt < 3 {
                        lookedAgainForRegion = true
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        continue
                    }
                    var rowRegions: [RegionInfo]?
                    if stripReading == .instrumentFamily, [.softwareInstrument, .drummer].contains(expectedTrackType),
                       case .found(let window) = arrangeWindow,
                       case .success(let inventory) = enumerateRegionItems(
                           runtime: runtime, requiringCompleteTraversal: true, keepingOutOfView: true, in: window
                       ), inventory.readsWholeTree, !inventory.rowsUnresolved, inventory.trackHeaderCount == currentTracks.count,
                       inventory.regions.allSatisfy({ currentTracks.indices.contains($0.info.trackIndex) }) {
                        rowRegions = inventory.regions.filter { $0.info.trackIndex == observedTrack.id }.map(\.info)
                    }
                    let reading = newTrackType(strip: stripReading, requested: expectedTrackType, rowRegions: rowRegions)
                    merged["type_verified"] = reading.type != .unknown
                    merged["observed_track_type"] = reading.type.rawValue
                    switch stripReading {
                    case .type:
                        merged["track_type_verification_source"] = "inspector_channel_strip"
                    case .instrumentFamily:
                        merged["track_type_verification_source"] = "inspector_channel_strip_instrument_family"
                    case .undetermined:
                        merged["observed_track_type"] = observedTrack.type.rawValue
                        merged["track_type_verification_source"] = "observed_header"
                    }
                    if reading.mismatch {
                        merged["write_attempted"] = true
                        merged["safe_to_retry"] = false
                        return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: merged))
                    }
                }
                return .success(HonestContract.encodeStateA(extras: merged))
            }

            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        var merged = extras
        merged["write_attempted"] = true
        merged["safe_to_retry"] = false
        merged["track_count_after"] = lastObservedCount ?? NSNull()
        if let beforeCount, let lastObservedCount {
            merged["observed_delta"] = lastObservedCount - beforeCount
        } else {
            merged["observed_delta"] = NSNull()
        }
        mergeReconcileExtras(
            &merged,
            kind: lastModal.kind,
            action: attemptedReconcileActionLabel(lastModal),
            newTrackAutoConfirmed: lastModal.kind == .mandatoryNewTrack && lastModal.actionAccepted,
            witnessSummary: lastModal.witnessSummary,
            refusal: lastModal.refusal,
            actionFailure: lastModal.actionFailure,
            unreadableReason: lastModal.unreadableReason,
            sheetScanFailureDetail: lastModal.sheetScanFailureDetail
        )
        // #883: every exit below gives up, and giving up used to leave this operation's New Track
        // sheet on screen for the next call to be refused on. Dismiss it and report the re-read.
        // The verdict below still keys on `lastModal`: a residual observed modal terminates the
        // request even when the pre-write track-count baseline was unreadable.
        var cleanup: NewTrackSheetCleanup?
        if newTrackSheetIsOwned, lastModal.kind == .mandatoryNewTrack {
            let result = await dismissOwnedNewTrackSheet(
                runtime: runtime,
                observationAttempts: newTrackSheetCleanupAttempts,
                observationDelayNanoseconds: newTrackSheetCleanupDelayNanoseconds
            )
            merged["new_track_sheet_cleanup"] = result.envelopeValue
            cleanup = result
        }
        // `dialog_present` must claim only what was actually observed.
        // `kind != .none` is a real blocker. An incomplete scan
        // (`!modalObservationIsComplete` while `kind == .none`) is a read
        // that did not answer — it must not be reported as "a dialog is
        // present", which is a claim about a control that was never seen.
        // `mergeReconcileExtras` above already records the honest
        // `reconciled_modal_observation: "incomplete"` for that case; this
        // flag must not contradict it.
        let realBlockerPresent = lastModal.kind != .none
        // After a cleanup the latest observation is its re-read, and these two flags describe
        // that, not the sheet it dismissed.
        let blockerStillPresent = cleanup.map { $0.postCleanupKind != .none } ?? realBlockerPresent
        merged["dialog_present"] = blockerStillPresent
        if blockerStillPresent {
            let terminal = merged.merging([
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "automatic_precondition_attempts_exhausted": true,
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]) { _, terminalValue in terminalValue }
            return .error(HonestContract.encodeStateC(
                error: .unsupportedState,
                hint: "An observed Logic modal remained open after bounded automatic reconciliation; "
                    + "the track may have been created. Do not repeat the request.",
                extras: terminal
            ))
        }
        // Only a settled, readable non-increase supports a refusal. A late increase
        // without two clean observations is still unverified (#538, #1991).
        guard !realBlockerPresent, lastModal.modalObservationIsComplete,
              let beforeCount, let lastObservedCount, lastObservedCount <= beforeCount else {
            merged["hint"] = "The track may have been created. Do not repeat the request."
            return .success(HonestContract.encodeStateB(
                reason: .retryExhausted,
                extras: merged
            ))
        }
        return .error(HonestContract.encodeStateC(
            error: .axWriteFailed,
            hint: "track count did not increase after '\(title)' click within 4×1s budget. "
                + "The track may appear late. Do not repeat the request.",
            extras: merged
        ))
    }

    private static func observedTrackStates(
        in arrangeWindow: AXLogicProElements.ArrangeWindowRead,
        runtime: AXLogicProElements.Runtime = .production
    ) -> [TrackState]? {
        guard case .found(let window) = arrangeWindow,
              case .read(let headers) = AXLogicProElements.allTrackHeadersRead(in: window, runtime: runtime)
        else { return nil }
        return headers.enumerated().map { index, header in
            AXValueExtractors.extractTrackState(from: header, index: index, runtime: runtime.ax)
        }
    }

    private static func observedCreatedTrack(
        before: [TrackState],
        after: [TrackState]
    ) -> TrackState? {
        let beforeSignatures = Set(before.map(trackCreationSignature))
        let newTracks = after.filter { !beforeSignatures.contains(trackCreationSignature($0)) }
        if newTracks.count == 1 {
            return newTracks[0]
        }
        guard after.count == before.count + 1 else { return nil }
        var prefix = 0
        while prefix < before.count,
              trackCreationSignature(before[prefix]) == trackCreationSignature(after[prefix]) {
            prefix += 1
        }
        guard prefix < after.count else { return nil }
        return after[prefix]
    }

    private static func trackCreationSignature(_ track: TrackState) -> String {
        [
            track.name,
            track.type.rawValue,
            // An unread toggle (#1040) is its own value here, never folded into "false".
            track.isMuted.map { String($0) } ?? "unread",
            track.isSoloed.map { String($0) } ?? "unread",
            track.isArmed.map { String($0) } ?? "unread",
            // ALWAYS EMPTY, and kept deliberately. Nothing populates `TrackState.color`, so this
            // component cannot move and a recoloured track produces an identical fingerprint — a
            // consumer comparing fingerprints will not see the change. That is not an oversight to
            // be fixed here: measured 2026-09-09 across 1406 elements to depth 16, including the
            // colour palette opened through View > Colors, Logic exposes no attribute of colour
            // type and no value naming one, so there is nothing for a reader to read
            // (`docs/observations/2026-09-09-no-attribute-value-anywhere-carries-a-track-colour`).
            //
            // The component stays rather than being deleted so that a future colour reader lights
            // it up without changing this string's shape, and the silence is written down here so
            // the next reader does not have to re-derive it. #448.
            track.color ?? ""
        ].joined(separator: "|")
    }

    /// A deletion count is State A only after a *subsequent*, clean modal
    /// observation. Every non-`none` reconcile kind is still a blocker here,
    /// even if its action was accepted: a successful action is evidence of an
    /// attempted recovery, not proof that the modal set is now settled clean.
    static func deletionCountCanCertifyStateA(
        observedTrackCountDecreased: Bool,
        settledCleanModalObservation: Bool
    ) -> Bool {
        observedTrackCountDecreased && settledCleanModalObservation
    }

    /// A reconciliation is settled clean only after a read that finds no
    /// blocking modal at all. A witnessed action is deliberately insufficient:
    /// its close witness concerns the action's target, while State A needs a
    /// fresh observation of the complete blocker set.
    static func deletionModalObservationIsSettledClean(
        _ outcome: ModalReconcileOutcome,
        arrangeWindowWasRead: Bool
    ) -> Bool {
        // The modal read answers "no blocker", which is truthful even when there is no main window
        // to hold one — during `project.new` there genuinely is not one yet. A track deletion is
        // different: the count it just read comes FROM the arrange window, so a decrement observed
        // while that window cannot be resolved is a transient AX failure wearing the shape of a
        // successful delete. Require the window here, where the requirement actually belongs,
        // rather than making every caller of the modal read pretend absence is unreadable.
        outcome.kind == .none
            && outcome.modalObservationIsComplete
            && arrangeWindowWasRead
    }

    /// Two complete clean reads make the delete State-A gate temporal rather
    /// than a single racy snapshot. The delete poll cadence is one second, so
    /// a decrement pays one additional ~1s observation interval before State A
    /// can be certified.
    static func deletionCleanObservationStreakIsSettled(
        _ consecutiveCleanObservationCount: Int
    ) -> Bool {
        consecutiveCleanObservationCount >= 2
    }

    static func defaultDeleteTrack(
        index: Int, name: String,
        runtime: AXLogicProElements.Runtime = .production
    ) async -> ChannelResult {
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "track.delete sent nothing: \(hint)",
                extras: ["operation": "track.delete", "track": index, "write_attempted": false]))
        }
        // EXACT matching is load-bearing: the same menu carries Delete Unused Tracks, which ends with the
        // same words in Japanese (measured 2026-08-17) and deletes tracks the caller never named.
        guard case .found(let item) = AXLogicProElements.menuItemRead(
            labelPath: [AXLocalePolicy.trackMenuBar, AXLocalePolicy.deleteTrackMenuItem], runtime: runtime),
              case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime) else {
            return refuse(.elementNotFound, "Track > \(AXLocalePolicy.deleteTrackMenuItem.canonical) was not found")
        }
        // The Track menu acts on the window in front, which can be a Marker List (measured on 12.3).
        _ = AXHelpers.performAction(window, kAXRaiseAction as String, runtime: runtime.ax)
        if menuItemShownEnabled(item, runtime: runtime) == false, await !refreshMenu(of: item, runtime) {
            return refuse(.unsupportedState, "Logic's Track menu stayed open")
        }
        guard let shownEnabled = menuItemShownEnabled(item, runtime: runtime) else {
            return refuse(.readbackUnavailable, "whether Logic offers the menu item could not be read")
        }
        // The deciding read: Logic deletes whatever is selected when the item is pressed, and offers no
        // delete that names its track. A header's shortcut menu acts on the selection too (measured).
        let lastRead = ContinuousClock.now
        guard let before = TrackRows(in: window, runtime: runtime) else {
            return refuse(.readbackUnavailable, "the track names and the selection could not be read")
        }
        if let (error, hint) = before.refusal(for: name, at: index) { return refuse(error, hint) }
        let isStack: Bool
        switch before.stackToDelete(
            at: index, tracksHidden: AXLogicProElements.hiddenTrackViewRead(headers: before.headers, in: window, runtime: runtime)?.shown == false,
            runtime: runtime.ax) {
        case .failure(let refusal): return refuse(refusal.error, refusal.hint)
        case .success(let stack): isStack = stack
        }
        // The names cannot tell which of two neighbours with one name went.
        let provable = isStack || before.goneBlock(at: index, in: before.names(without: index)) == 1
        guard OperationTraceContext.claimDeadlineEffect("track_delete", rejectTaskCancellationWithoutContext: true) else {
            return refuse(.cancelled, "the request ended before the menu item was pressed")
        }
        let gap = TrackRows.milliseconds(since: lastRead)
        let pressReturned = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax)
        let arrangeWindow = AXLogicProElements.ArrangeWindowRead.found(window)

        var extras: [String: Any] = [
            "operation": "track.delete", "via": "track_menu_item", "track": index, "track_name": name,
            "write_attempted": true, "press_returned": pressReturned, "menu_item_shown_enabled": shownEnabled,
            "verify_source": "track_names_in_order", "read_to_press_ms": gap, "is_track_stack": isStack,
            "track_count_before": before.names.count, "requested_delta": -1, "provable_by_name": provable,
        ]

        // #346: a channel-strip delete raises a "delete channel strips…" confirm
        // sheet, and a delete that empties the project raises the mandatory New
        // Track sheet (Cancel disabled, Escape inert) — both wedge Logic until
        // reconciled. Each sheet KIND receives at most one direct action while
        // it remains visible; a sequential delete-confirm → mandatory-New-Track
        // transition can therefore reconcile both without double-pressing either.
        // Reconciliation is ADDITIVE:
        // State A below still requires a real decrement, so auto-Creating a
        // replacement track on delete-to-zero correctly stays an honest State B
        // rather than a fabricated success.
        var reconcileKind = ModalReconciliation.BlockingModalKind.none
        var reconcileAction = "none"
        // #453: an acknowledgement the executor declined must reach the envelope.
        // Kept beside kind/action so a refusal on any attempt survives to the
        // result, rather than being overwritten by a later clean pass.
        var reconcileRefusal: AlertAcknowledgeRefusal?
        var reconcileActionFailure: AXHelpers.AXActionError?
        var reconcileWitnessSummary: ModalReconcileWitnessSummary?
        var reconcileUnreadableReason: ModalReadFailure?
        // #549: which exact node/scan the sheet scan gave up on, mirrored
        // beside `reconcileUnreadableReason` at every site that sets/clears it.
        var reconcileSheetScanFailureDetail: ModalSheetScanFailureDetail?
        // #1077: the one-action-per-kind rule lives in `ModalActionLatch`, shared
        // with the MCU automation watch. It also keeps what was done about each
        // kind, so a kind seen again after a different one still reports its
        // own action.
        var modalLatch = ModalActionLatch()
        var mandatoryNewTrackReconciliationPerformed = false
        var consecutiveCleanModalObservations = 0

        // Absorbs one modal reading into the envelope's provenance. A poll
        // passes its observation and then, when the executor ran, the
        // executor's own read, in the order they were taken (#1077): a blocker
        // the observation saw is kept even when the fresh read then fails or
        // finds nothing.
        func absorbModalReading(_ outcome: ModalReconcileOutcome) {
            if outcome.kind != .none {
                reconcileKind = outcome.kind
                // Never claim a decision label as an action when no direct
                // press/key event was issued. A kind something acted on keeps
                // its own action and witness whenever it is seen again; a kind
                // nothing acted on reports `none` and does not inherit another
                // kind's witness.
                if let acted = modalLatch.action(on: outcome.kind) {
                    reconcileAction = reconcileActionLabel(acted.decision)
                    reconcileWitnessSummary = acted.witnessSummary
                } else {
                    reconcileAction = "none"
                    reconcileWitnessSummary = outcome.witnessSummary
                }
                if let refusal = outcome.refusal { reconcileRefusal = refusal }
                if let actionFailure = outcome.actionFailure { reconcileActionFailure = actionFailure }
                if let unreadableReason = outcome.unreadableReason {
                    reconcileUnreadableReason = unreadableReason
                    reconcileSheetScanFailureDetail = outcome.sheetScanFailureDetail
                }
                // `mandatoryNewTrackReconciliationPerformed` feeds both
                // `mandatory_track_reconciliation_performed` and
                // `new_track_dialog_auto_confirmed` below. `actionAttempted`
                // is true even when AX rejected the press (e.g. -25202 on a
                // stale Create button); only `actionAccepted` means AX itself
                // took the click.
                if outcome.kind == .mandatoryNewTrack, outcome.actionAccepted {
                    mandatoryNewTrackReconciliationPerformed = true
                }
            } else if outcome.modalObservationIsComplete {
                // A complete clean pass proves the prior visible kinds closed,
                // so a later instance is eligible for one fresh direct action.
                modalLatch.reopen()
                reconcileUnreadableReason = nil
                reconcileSheetScanFailureDetail = nil
            } else if let unreadableReason = outcome.unreadableReason {
                // An incomplete no-modal answer is neither a blocker nor a
                // clean pass. Preserve its diagnostic and leave the action
                // latch intact until a later complete observation settles it.
                reconcileUnreadableReason = unreadableReason
                reconcileSheetScanFailureDetail = outcome.sheetScanFailureDetail
            }
        }

        // `nil` means no post-delete rail read succeeded. Do not initialize this
        // from `before.names.count`: serialising that pre-delete number as "after" makes
        // four unreadable polls externally indistinguishable from four observed
        // no-delta polls.
        var lastObserved: [String]?
        for attempt in 0..<4 {
            try? await Task.sleep(nanoseconds: 250_000_000)

            // An unreadable rail is not an empty one: nil proves nothing.
            let current = TrackRows(in: window, runtime: runtime)
            if let current {
                lastObserved = current.names
                extras["deleted_tracks"] = current.missing(from: before.names)
                if current.names != before.names { extras["undo"] = "logic_edit undo brings back what this delete took" }
            }
            // Observe first, then action only once for that visible sheet kind.
            // This bounds a Create press without globally wedging a later,
            // different blocker in the same delete operation. The executor's
            // fresh read is handed the kinds already acted on and declines
            // them, so finding one of those again does not press it again.
            let step = await modalLatch.poll(
                observe: {
                    observeModalAfterMutation(
                        isDeleteContext: true,
                        arrangeWindow: arrangeWindow,
                        runtime: runtime
                    )
                },
                reconcile: { withholding in
                    await reconcileAfterMutation(
                        isDeleteContext: true,
                        withholding: withholding,
                        runtime: runtime
                    )
                }
            )
            let observed = step.observed
            absorbModalReading(observed)
            if let reconciled = step.reconciled { absorbModalReading(reconciled) }
            let gone = current.flatMap { before.goneBlock(at: index, in: $0.names) }
            let targetIsGone = provable && (isStack ? gone != nil : gone == 1)
            if targetIsGone,
               deletionModalObservationIsSettledClean(
                   // The direct recovery path may perform a fresh read in
                   // order to bind an action to its classifier. That later
                   // read is not this poll's sheet observation, so it cannot
                   // turn a sheet we just saw on `arrangeWindow` into clean.
                   // Only `observed` shares the count's resolved window.
                   observed,
                   arrangeWindowWasRead: true
               ) {
                consecutiveCleanModalObservations += 1
            } else {
                consecutiveCleanModalObservations = 0
            }
            if deletionCountCanCertifyStateA(
                observedTrackCountDecreased: targetIsGone,
                settledCleanModalObservation: deletionCleanObservationStreakIsSettled(
                    consecutiveCleanModalObservations
                )
            ) {
                extras["track_count_after"] = lastObserved?.count ?? NSNull()
                extras["observed_delta"] = gone.map { -$0 } ?? NSNull()
                mergeReconcileExtras(
                    &extras,
                    kind: reconcileKind,
                    action: reconcileAction,
                    newTrackAutoConfirmed: mandatoryNewTrackReconciliationPerformed,
                    witnessSummary: reconcileWitnessSummary,
                    refusal: reconcileRefusal,
                    actionFailure: reconcileActionFailure,
                    unreadableReason: reconcileUnreadableReason,
                    sheetScanFailureDetail: reconcileSheetScanFailureDetail
                )
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 750_000_000)
            }
        }

        extras["track_count_after"] = lastObserved?.count ?? NSNull()
        extras["observed_delta"] = lastObserved.map { $0.count - before.names.count } ?? NSNull()
        extras["safe_to_retry"] = false
        if reconcileKind == .mandatoryNewTrack {
            extras["mandatory_track_reconciliation_performed"] = mandatoryNewTrackReconciliationPerformed
        }
        mergeReconcileExtras(
            &extras,
            kind: reconcileKind,
            action: reconcileAction,
            newTrackAutoConfirmed: mandatoryNewTrackReconciliationPerformed,
            witnessSummary: reconcileWitnessSummary,
            refusal: reconcileRefusal,
            actionFailure: reconcileActionFailure,
            unreadableReason: reconcileUnreadableReason,
            sheetScanFailureDetail: reconcileSheetScanFailureDetail
        )
        return .success(HonestContract.encodeStateB(
            reason: .retryExhausted,
            extras: extras
        ))
    }

    private static func clickTrackMenu(
        _ menuItemTitle: String,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        clickTrackMenu([menuItemTitle], runtime: runtime)
    }

    /// The bar comes from `AXLocalePolicy.trackMenuBar` and nowhere else.
    ///
    /// It used to default to `menuName: "트랙", englishMenuName: "Track"` and put those two ahead
    /// of the policy's labels so "an explicit override wins". No caller ever overrode them, the
    /// policy already carried both, and the pair was the last Korean literal on this path -- while
    /// the LabelSet it shadowed now holds all ten languages Logic ships.
    private static func clickTrackMenu(
        _ menuItemTitles: [String],
        runtime: AXLogicProElements.Runtime = .production,
        permittingWrite: (() -> Bool)? = nil
    ) -> ChannelResult {
        // #519: the menu-bar spellings live in AXLocalePolicy now rather than in this array. The
        // Japanese `トラック` was measured on Logic 12.3 with `AppleLanguages=ja` and is a third
        // spelling, not a variant of either of the others; without it every menu-driven track
        // operation returned `element_not_found` on a Japanese Logic. That measurement is preserved
        // in `AXLocalePolicy.trackMenuBar`, where a fourth measured language can join it instead of
        // becoming a fourth element in a literal here.
        //
        // The caller-supplied names still come first so an explicit override wins, and the policy's
        // labels are appended rather than replacing them.
        for menuTitle in AXLocalePolicy.trackMenuBar.labels {
            for itemTitle in menuItemTitles {
                guard let item = AXLogicProElements.menuItem(path: [menuTitle, itemTitle], runtime: runtime) else {
                    continue
                }
                guard permittingWrite?() ?? true else { return .error("Track menu target changed before actuation") }
                // The tracks decide, not the answer: a press answered as failed may have worked (#1991).
                let refusal = Press.once(item, runtime: runtime.ax)
                return .success("{\"menu_clicked\":\"\(itemTitle)\"" + (refusal.map { ",\"ax_status\":\"\($0)\"" } ?? "") + "}")
            }
        }
        let joinedTitles = menuItemTitles.joined(separator: " | ")
        return .notSent("Cannot find menu item: \(AXLocalePolicy.trackMenuBar.canonical) > \(joinedTitles)")
    }

}

/// Counts Logic activations made on behalf of one request (#1906).
final class ActivationWitness: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func mark() { lock.lock(); count += 1; lock.unlock() }
    var activated: Bool { lock.lock(); defer { lock.unlock() }; return count > 0 }
}
