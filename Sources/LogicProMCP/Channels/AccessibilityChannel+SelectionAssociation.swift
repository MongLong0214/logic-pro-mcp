@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// Explicit held-rail selections, not a name/ordinal join or a global census.
    /// A held passive focus plus this Mixer's actual selected-child relationship
    /// can also start an explicitly owned, exposed-header observation.
    final class HeldSelectionAssociation: @unchecked Sendable {
        var waitForMixerSelection: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        private static let selectionSettlementDelays: [Duration] = [
            .milliseconds(30), .milliseconds(30), .milliseconds(30),
            .milliseconds(120), .milliseconds(240), .milliseconds(480),
        ]

        struct Pair: @unchecked Sendable {
            let track: AXTrackBinding.Binding
            let strip: AXMixerStripBinding.Binding
            var source = "held_exclusive_selection_focus"
        }

        /// Immutable before-image for one bounded focus handoff after Logic
        /// replaces the focused selected strip, or the complete Mixer-strip census,
        /// while retaining the selected Track header.
        /// The header/selected-child relationship is the identity witness; row
        /// position, names and routing captions are deliberately absent.
        struct OriginalHeaderFocusBaseline: @unchecked Sendable {
            let app: AXUIElement
            let pid: pid_t
            let window: AXUIElement
            let title: String
            let document: String
            let rail: AXUIElement
            let railPath: [AXUIElement]
            let headers: [AXUIElement]
            let mixer: AXUIElement
            let mixerPath: [AXUIElement]
            let strips: [AXUIElement]
            let focus: AXUIElement
            let selectedHeader: AXUIElement
            let transport: AXLogicProElements.ObservedTransportActivity
            let transportPaths: [[AXUIElement]]
            let viewport: [ViewportControl]
            let viewportPaths: [[AXUIElement]]
            let mixerGeometry: MixerViewportGeometry

            func stillFocused(runtime: AXLogicProElements.Runtime) -> Self? {
                guard let current: AXUIElement = AXHelpers.getAttribute(app,
                    kAXFocusedUIElementAttribute as String, runtime: runtime.ax),
                    CFEqual(current, focus) else { return nil }
                return self
            }
        }

        struct OriginalHeaderFocusHandoff: @unchecked Sendable {
            let baseline: OriginalHeaderFocusBaseline
            let selectedChild: AXUIElement
            let replacementFocus: AXUIElement
            let strips: [AXUIElement]

            func isRestored(by renewal: AccessibilityChannel.OriginalHeaderSourceRenewal,
                            runtime: AXLogicProElements.Runtime) -> Bool {
                let matches = renewal.observedPairs.filter {
                    CFEqual($0.track.window, baseline.window)
                        && CFEqual($0.track.header, baseline.selectedHeader)
                        && $0.track.document.utf8.elementsEqual(baseline.document.utf8)
                        && CFEqual($0.strip.strip, selectedChild)
                }
                guard matches.count == 1,
                      renewal.observedPairs.filter({ CFEqual($0.strip.strip, selectedChild) }).count == 1,
                      CFEqual(renewal.observation.originalFocus, replacementFocus),
                      CFEqual(renewal.observation.originalSelectedChild ?? replacementFocus, selectedChild),
                      CFEqual(renewal.observation.headers[renewal.observation.originalIndex],
                        baseline.selectedHeader),
                      renewal.observation.strips.count == strips.count,
                      zip(renewal.observation.strips, strips).allSatisfy({ CFEqual($0, $1) }),
                      renewal.observation.effects.restoration == "restored",
                      renewal.permits(runtime: runtime) else { return false }
                return true
            }
        }
        typealias ViewportControl = (element: AXUIElement, value: Double, zoomDescription: String?)
        let logic: AXLogicProElements.Runtime
        let app: AXUIElement
        let pid: pid_t
        let window: AXUIElement
        let document: String
        let title: String
        let rail: AXUIElement
        let railPath: [AXUIElement]
        let headers: [AXUIElement]
        let mixer: AXUIElement
        private(set) var strips: [AXUIElement]
        let path: [AXUIElement]
        // Clicks, keys and menus need Logic in front. Accessibility selection does not: the
        // process, window, document, census, selection and focus prove a pair in any app order.
        private let requiresFrontmost: Bool
        let originalIndex: Int
        let originalFocus: AXUIElement
        // A passive rail can keep focus while Logic replaces the newly selected strip.
        // Capture the census before navigation, never from a post-write replacement.
        private var settlingSelection = false
        private var stripIdentities: [MemberIdentity?] = []

        private func captureIdentitiesBeforeFirstWrite() {
            guard stripIdentities.isEmpty, let originalRailFocus,
                  railPath.contains(where: { CFEqual($0, originalRailFocus) })
                    || mixerGroupPath.map({ Self.isInspectorStrip($0, ax: logic.ax) }) == true else { return }
            stripIdentities = strips.map { MemberIdentity.strip($0, ax: logic.ax) }
        }

        let transport: AXLogicProElements.ObservedTransportActivity
        let transportPaths: [[AXUIElement]]
        let viewport: [ViewportControl]
        let viewportPaths: [[AXUIElement]]
        private var expectedViewport: [ViewportControl]
        private var expectedMixerViewport: MixerViewportGeometry?
        /// Only the reading of a whole wide Mixer uses a bar in its own gutter: it has to go to the middle and back.
        /// For a selection the frames of the strips say whether they moved. When the bar was used there too, a session
        /// of 4 tracks was scrolled and the write refused (13.0.1, set_send_output_verified).
        private var usesGutterBar = false
        private let stackScroll: StackSelection?
        private var expectedIndex: Int
        private var expectedFocus: AXUIElement
        private var originalSelectedChild: AXUIElement?
        private var expectedSelectedChild: AXUIElement?
        private var mixerSelectionByHeader: [Int: AXUIElement] = [:]
        private var railSelectionProvenNoEffect = false
        private var scrollLandedElsewhere = false
        private(set) var selectionWrites = 0
        private(set) var unresolvedSharedHeaders = Set<Int>()
        private(set) var unchangedSelectionHeaders = Set<Int>()
        private var mixerFirst = false
        var permitsForwardProof: (@Sendable () -> Bool)?
        private let originalRailFocus: AXUIElement?
        private let mixerGroupPath: [AXUIElement]?
        private let originalHeaderFocus: OwnedTrackStackObservationNavigation.ReadFocusScope.PassiveHeaderReadFocus?
        private let retainedTrackBindings: [AXTrackBinding.Binding]?
        /// Where custody ended, for the log line of `lost`.
        private var lossLine: UInt?
        private func lose(_ line: UInt = #line) -> Bool {
            lossLine = lossLine ?? line
            lost = true
            return false
        }
        private var lost = false {
            didSet { if lost, !oldValue { logRefusal("association_custody_lost" + (lossLine.map { " at=\($0)" } ?? "")) } }
        }
        private var preparedPopulationFocusRestorationPending = false
        private var preparedPopulationFocusIsActive = false
        private(set) var effects = SessionPopulationObservation.UIEffects() {
            didSet {
                if let reason = effects.reason, oldValue.reason == nil { logRefusal(reason) }
            }
        }
        /// #1688: the association step now running and the rail's selected-header count when it
        /// began, for the refusal diagnostic below.
        private var diagnosticStep = "entry"
        // Entry failures cannot sample AX after losing custody. Preserve the
        // deciding checkpoint without performing another read on that path.
        private var entryCheckpoint: String?
        private func markEntry(_ checkpoint: String) {
            if entryCheckpoint != nil { entryCheckpoint = checkpoint }
        }
        private var diagnosticSelectionBefore: Int?

        private struct MemberIdentity: Equatable {
            let role: String
            let name: [UInt8]
            let frame: CGRect

            static func strip(_ element: AXUIElement, ax: AXHelpers.Runtime) -> MemberIdentity? {
                guard let role = AXHelpers.getRole(element, runtime: ax),
                      let frame = frame(element, ax: ax), !frame.isEmpty, !frame.isInfinite,
                      frame.origin.x.isFinite, frame.origin.y.isFinite,
                      frame.width.isFinite, frame.height.isFinite,
                      case .success(.some(let name)) = AXPluginInstanceIdentity.stripNameResult(element, runtime: ax),
                      !name.isEmpty else { return nil }
                return .init(role: role, name: Array(name.utf8), frame: frame)
            }

            private static func frame(_ element: AXUIElement, ax: AXHelpers.Runtime) -> CGRect? {
                guard let origin = AXHelpers.getPosition(element, runtime: ax),
                      let size = AXHelpers.getSize(element, runtime: ax) else { return nil }
                return CGRect(origin: origin, size: size)
            }
        }

        private var retiredStrips: [(element: AXUIElement, index: Int)] = []

        private func renewed(_ element: AXUIElement) -> AXUIElement {
            guard let prior = retiredStrips.first(where: { CFEqual($0.element, element) }) else { return element }
            return strips[prior.index]
        }

        // Admit only one changed handle, and only when the independent selected-child
        // read identifies that exact replacement. Header custody remains strict.
        private func adoptSelectedStrip(_ current: [AXUIElement]) {
            guard settlingSelection, current.count == strips.count, stripIdentities.count == strips.count,
                  let i = strips.indices.first(where: { !CFEqual(strips[$0], current[$0]) }),
                  strips.indices.allSatisfy({ $0 == i || CFEqual(strips[$0], current[$0]) }),
                  !current.contains(where: { CFEqual($0, strips[i]) }),
                  !strips.contains(where: { CFEqual($0, current[i]) }),
                  !retiredStrips.contains(where: { $0.index != i && CFEqual($0.element, current[i]) }),
                  let expected = stripIdentities[i], MemberIdentity.strip(current[i], ax: logic.ax) == expected,
                  case .observed(let child) = AXMixerStripBinding.selectedChildRead(of: mixer,
                    census: current, runtime: logic.ax, permittingRead: {
                        (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                    }), CFEqual(child, current[i]) else { return }
            settlingSelection = false
            retiredStrips.append((strips[i], i))
            strips = current
            expectedFocus = renewed(expectedFocus)
            originalSelectedChild = originalSelectedChild.map(renewed)
            expectedSelectedChild = expectedSelectedChild.map(renewed)
            mixerSelectionByHeader = mixerSelectionByHeader.mapValues(renewed)
        }

        /// The names of the held strips, when an inspection read them from these same elements.
        private var censusLabels: [String]?

        func retainCensusLabels(_ rows: [ChannelStripState]) {
            guard censusLabels == nil, rows.count == strips.count, zip(rows, strips).allSatisfy({ row, strip in
                row.physicalBinding?.matches(.init(window: window, mixer: mixer, strip: strip, document: document)) == true
            }) else { return }
            let labels = zip(rows, strips).compactMap { row, strip in
                row.name ?? (AXLogicProElements.isMasterStrip(strip, runtime: logic.ax) ? "" : nil)
            }
            if labels.count == strips.count { censusLabels = labels }
        }

        /// The caller proves this census right after, so the names belong to these elements.
        func retainCensusLabels() {
            guard censusLabels == nil else { return }
            let labels = AXMixerStripBinding.stripLabels(strips, runtime: logic.ax)
            if labels.count == strips.count { censusLabels = labels }
        }

        func retainCensusLabels(from prior: HeldSelectionAssociation) {
            guard censusLabels == nil, let labels = prior.censusLabels, CFEqual(prior.window, window),
                  CFEqual(prior.mixer, mixer), prior.document.utf8.elementsEqual(document.utf8),
                  Self.same(prior.strips, strips) else { return }
            censusLabels = labels
        }

        // owned() has proved this app, window, document, rail and Mixer path before the
        // strips, and reads the document again after them. A strip binding held outside
        // keeps its retired element, so it still has to be renewed before any use:
        // see successor(of:) and OriginalHeaderSourceRenewal.current(runtime:).
        // One redraw per complete proof, only the one our own Input reading caused, and none
        // while its menu is still open.
        private var redrawAwaitsProof = false
        private func adoptRedrawnCensus(_ current: [AXUIElement], ownedPopup: AXUIElement?) {
            guard let censusLabels, !redrawAwaitsProof, ownedPopup == nil,
                  AccessibilityChannel.ownInputMenu?.pressed == true,
                  AccessibilityChannel.checkedOutputPopupMenus(in: mixer, runtime: logic.ax)?.isEmpty == true,
                  logic.onScreenWindowList().map({ LogicOnScreenWindows.popupMenuCount($0, logicPID: pid) == 0 }) == true,
                  AXMixerStripBinding.isRedraw(current, of: strips, labels: censusLabels,
                runtime: logic.ax) else { return }
            let replaced = strips.indices.filter { !CFEqual(strips[$0], current[$0]) }
            retiredStrips += replaced.map { (element: strips[$0], index: $0) }
            strips = current
            expectedFocus = renewed(expectedFocus)
            originalSelectedChild = originalSelectedChild.map(renewed)
            expectedSelectedChild = expectedSelectedChild.map(renewed)
            mixerSelectionByHeader = mixerSelectionByHeader.mapValues(renewed)
            redrawAwaitsProof = true
            Log.info("Held Mixer census redrawn: count=\(strips.count), replaced=\(replaced), names and order equal", subsystem: "ax")
        }

        /// With the focus on the Mixer's group the focus check asks the selected strip for its role. Closing our own Input
        /// menu can have retired that strip, and the check then ended custody before owned() could take the new
        /// elements over (13.0.1: every second input menu of a session). The complete proof follows in permitsRead().
        private func adoptOwnRedraw() {
            guard !lost, mixerGroupPath != nil, let child = expectedSelectedChild,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  AXHelpers.getRole(child, runtime: logic.ax) == nil,
                  let live = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: logic.ax)?.strips
            else { return }
            adoptRedrawnCensus(live, ownedPopup: nil)
        }

        var hasRetiredStrips: Bool { !retiredStrips.isEmpty }

        /// The binding of the same held strip after an adopted redraw, or the binding itself.
        /// It reads nothing; the caller proves the result against this scope before using it.
        func successor(of binding: AXMixerStripBinding.Binding) -> AXMixerStripBinding.Binding {
            guard CFEqual(binding.window, window), CFEqual(binding.mixer, mixer),
                  binding.document.utf8.elementsEqual(document.utf8),
                  !strips.contains(where: { CFEqual($0, binding.strip) }) else { return binding }
            return .init(window: window, mixer: mixer, strip: renewed(binding.strip), document: document)
        }

        private func beginDiagnosticStep(_ step: String) {
            diagnosticStep = step
            diagnosticSelectionBefore = diagnosticSelectionCount()
        }

        // Diagnostics are optional, even during restoration. A previous AX read
        // may have outlasted the acquisition, so renew before each sample.
        private var maySampleDiagnostics: Bool {
            !lost && (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
        }

        private func diagnosticSelectionCount() -> Int? {
            var count = 0
            for header in headers {
                guard maySampleDiagnostics,
                      let selected = AXValueExtractors.extractSelectedState(header, runtime: logic.ax) else { return nil }
                if selected { count += 1 }
            }
            return count
        }

        /// #1688: one structured line per refusal or failed verification on the association
        /// path, through the server log (stderr), never stdout. It carries only the reason code,
        /// the step, the observed selected-header counts and the focused element's AX role
        /// constant: no Logic UI text and no track names.
        static func refusalDiagnosticLine(reason: String, step: String, selectionBefore: Int?,
                                          selectionAfter: Int?, focusRole: String?) -> String {
            "association_refusal reason=\(reason) step=\(step)"
                + " selection_before=\(selectionBefore.map(String.init) ?? "unread")"
                + " selection_after=\(selectionAfter.map(String.init) ?? "unread")"
                + " focus_role=\(focusRole ?? "unread")"
        }

        private func logRefusal(_ reason: String) {
            // The held focus, not a fresh application focus read: a diagnostic must not sample
            // (and so take part in) a focus transition the refusal has just declined to wait for.
            Log.info(Self.refusalDiagnosticLine(reason: reason, step: entryCheckpoint ?? diagnosticStep,
                selectionBefore: diagnosticSelectionBefore,
                selectionAfter: diagnosticStep == "entry" ? nil : diagnosticSelectionCount(),
                focusRole: maySampleDiagnostics ? AXHelpers.getRole(expectedFocus, runtime: logic.ax) : nil),
                subsystem: "ax")
        }

        var hasPreparedPopulationFocusToRestore: Bool {
            preparedPopulationFocusRestorationPending
        }

        // LB-242. Only selection-authorized callers may leave a strip retired before entry.
        // The reader still has to qualify the landing from scratch.
        static func enteringSelection(window: AXUIElement, logic: AXLogicProElements.Runtime,
            expectedProject: TargetDescriptor?, requiresProjectReference: Bool,
            retainedMixerSource source: AXMixerStripBinding.Binding? = nil,
            mayMove: () -> Bool, effects: inout SessionPopulationObservation.UIEffects) -> HeldSelectionAssociation? {
            var rejected: AXUIElement?
            func read() -> HeldSelectionAssociation? {
                HeldSelectionAssociation(window: window, logic: logic, expectedProject: expectedProject,
                    requiresProjectReference: requiresProjectReference, allowsSelectedChildRailEntry: true,
                    allowsMixerGroupEntry: true, retainedMixerSource: source, requiresFrontmost: source == nil,
                    rejectedMixerFocus: { rejected = $0 })
            }
            if let held = read() { return held }
            let ax = logic.ax
            guard let dead = rejected, mayMove(),
                  AXHelpers.getRole(dead, runtime: ax) == kAXLayoutItemRole as String,
                  let app = AXLogicProElements.appRoot(runtime: logic),
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: ax),
                  CFEqual(main, window),
                  let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: ax),
                  CFEqual(focused, window), Self.path(dead, to: window, ax: ax) == nil else { return nil }
            switch AXHelpers.getNonHelpAttributes(dead, [kAXWindowAttribute as String], runtime: ax)[0] {
            case .success(nil): break
            case .failure(let error) where error.isDefinitiveAbsence: break
            default: return nil
            }
            let mixer: AXUIElement
            if let source {
                guard source.currentIndex(runtime: logic) != nil else { return nil }
                mixer = source.mixer
            } else {
                let outer = AXHelpers.HelpReadGuard.current
                let lookup = AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { outer?.stopped == true })) {
                    try? AXLogicProElements.mixerPopulationAreaLookup(in: window, runtime: logic,
                        requiresCompleteAbsence: true, checking: { try SessionPopulationObservation.requireOwnedAcquisition() })
                }
                guard case .found(let area) = lookup?.lookup else { return nil }
                mixer = area
            }
            guard Self.path(mixer, to: window, ax: ax) != nil,
                  let census = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: ax),
                  !census.strips.contains(where: { CFEqual($0, dead) }),
                  case .observed(let child) = AXMixerStripBinding.selectedChildRead(of: mixer, census: census.strips, runtime: ax),
                  AXHelpers.isAttributeSettable(child, kAXFocusedAttribute as String, runtime: ax) == true,
                  let current: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: ax),
                  CFEqual(current, dead), mayMove(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
            else { return nil }
            effects.navigationPerformed = true
            effects.attempted.append("mixer_focus_reacquisition")
            effects.restoration = "not_restored"
            _ = AXHelpers.setAttribute(child, kAXFocusedAttribute as String, NSNumber(value: true), runtime: ax)
            // Logic can name the new focus a moment after the write.
            var landing: AXUIElement?
            _ = ReadbackPoll.until(bound: 300_000, step: 20_000, confirm: false) {
                landing = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: ax)
                return landing.map { !CFEqual($0, dead) } == true
            }
            guard let landed = landing else { return nil }
            guard !CFEqual(landed, dead) else {
                effects.restoration = "restored"
                return nil
            }
            effects.changed.append("keyboard_focus_replacement")
            guard let held = read(), CFEqual(held.mixer, mixer), CFEqual(held.originalFocus, landed),
                  CFEqual(landed, child) || (held.mixerGroupPath != nil
                      && held.path.dropFirst().first.map { CFEqual($0, landed) } == true),
                  case .observed(let selected) = held.selectedChildRead(), CFEqual(selected, child) else { return nil }
            effects.restoration = "restored"
            return held
        }

        init?(window: AXUIElement, logic: AXLogicProElements.Runtime,
              expectedProject: TargetDescriptor?, requiresProjectReference: Bool,
              allowsSelectedChildRailEntry: Bool = false,
              allowsMixerGroupEntry: Bool = false,
              retainedHeaderFocus: OwnedTrackStackObservationNavigation.ReadFocusScope.PassiveHeaderReadFocus? = nil,
              retainedTrackBindings: [AXTrackBinding.Binding]? = nil,
              restorationBaseline: HeldSelectionAssociation? = nil,
              retainedMixerSource: AXMixerStripBinding.Binding? = nil,
              requiresFrontmost: Bool = true, stackScroll: StackSelection? = nil,
              entryRefused: (String) -> Void = { _ in },
              rejectedMixerFocus: (AXUIElement) -> Void = { _ in }) {
            // The existing foreground AX probe requires this CLI process's
            // window-server connection; a missing/foreign PID still refuses.
            _ = logic.onScreenWindowList()
            var step = "window"
            func at(_ next: String) -> Bool { step = next; return true }
            func refuse() {
                entryRefused(step)
                // For the log only: it must not read Help, which can move the focus.
                let outer = AXHelpers.HelpReadGuard.current
                AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { outer?.stopped == true })) {
                    let focus: AXUIElement? = AXLogicProElements.appRoot(runtime: logic)
                        .flatMap { AXHelpers.getAttribute($0, kAXFocusedUIElementAttribute as String, runtime: logic.ax) }
                    let path = focus.flatMap { Self.path($0, to: window, ax: logic.ax) } ?? []
                    Log.info("association_refusal reason=view_not_held step=\(step) focus=\(path.map { AXHelpers.getRole($0, runtime: logic.ax) ?? "?" }) "
                        + "retained_mixer=\(retainedMixerSource != nil)", subsystem: "ax")
                }
            }
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let pid = logic.logicProPID(), let app = AXLogicProElements.appRoot(runtime: logic),
                  let title = AXHelpers.getTitle(window, runtime: logic.ax),
                  case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  let url = URL(string: document), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost",
                  retainedMixerSource.map({ CFEqual($0.window, window)
                      && $0.document.utf8.elementsEqual(document.utf8) }) ?? true,
                  !requiresProjectReference || (
                    expectedProject?.projectName?.utf8.elementsEqual(AccessibilityChannel.projectName(fromWindowTitle: title).utf8) == true
                    && expectedProject?.projectFilePath?.utf8.elementsEqual(url.path.utf8) == true),
                  at("track_rail"),
                  let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: logic),
                  let railPath = Self.path(rail, to: window, ax: logic.ax),
                  at("track_headers"),
                  case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: logic),
                  headers.count > 1,
                  retainedTrackBindings.map({ bindings in
                      bindings.count == headers.count && zip(bindings, headers).allSatisfy { binding, header in
                          CFEqual(binding.window, window) && CFEqual(binding.header, header)
                              && binding.document.utf8.elementsEqual(document.utf8)
                              && (binding.exposure?.isCurrent ?? true)
                      }
                  }) ?? true,
                  at("one_selected_track"),
                  let selected = stackScroll?.rail.selected.firstIndex(of: true) ?? Self.exclusiveIndex(headers, ax: logic.ax),
                  stackScroll.map({ Self.same($0.rail.headers, headers) }) ?? true,
                  at("keyboard_focus"),
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  retainedHeaderFocus.map({ CFEqual($0.focus, focus) && CFEqual($0.window, window)
                      && CFEqual($0.rail, rail) && CFEqual($0.header, headers[selected]) && $0.permits() }) ?? true,
                  at("mixer_of_focus") else { refuse(); return nil }
            guard let entry = Self.entryMixer(focus: focus, window: window, railPath: railPath,
                    allowsMixerGroupEntry: allowsMixerGroupEntry,
                    logic: logic, allowsSelectedChildRailEntry: allowsSelectedChildRailEntry,
                    retainedHeaderFocus: retainedHeaderFocus, retainedMixer: retainedMixerSource?.mixer,
                    enteringGroup: { step = "entry_mixer_group" }) else {
                rejectedMixerFocus(focus)
                refuse()
                return nil
            }
            let mixer = entry.mixer
            guard at("mixer_strips"), let enumeration = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: logic.ax),
                  entry.groupPath != nil || enumeration.strips.filter({ CFEqual($0, focus) }).count == 1
                    || (allowsSelectedChildRailEntry && (railPath.contains { CFEqual($0, focus) }
                        || retainedHeaderFocus != nil)),
                  let path = Self.path(mixer, to: window, ax: logic.ax) else {
                rejectedMixerFocus(focus)
                refuse()
                return nil
            }
            guard at("viewport"),
                  let viewport = Self.viewport(window, ax: logic.ax),
                  let viewportPaths = Self.viewportPaths(viewport, window: window, ax: logic.ax),
                  at("transport"),
                  let activity = try? AXLogicProElements.observedTransportActivity(in: window, runtime: logic,
                    checking: { try SessionPopulationObservation.requireOwnedAcquisition() }),
                  !activity.isPlaying, !activity.isRecording,
                  let playPath = Self.path(activity.play, to: window, ax: logic.ax),
                  let recordPath = Self.path(activity.record, to: window, ax: logic.ax),
                  playPath.contains(where: { CFEqual($0, activity.controlBar) }),
                  recordPath.contains(where: { CFEqual($0, activity.controlBar) }) else { refuse(); return nil }
            self.stackScroll = stackScroll
            self.requiresFrontmost = requiresFrontmost
            self.logic = logic; self.app = app; self.pid = pid; self.window = window
            self.title = title; self.document = document; self.rail = rail; self.railPath = railPath; self.headers = headers
            self.mixer = mixer; strips = enumeration.strips; self.path = path
            originalIndex = selected; originalFocus = restorationBaseline?.originalFocus ?? focus
            expectedIndex = selected; expectedFocus = focus
            originalRailFocus = enumeration.strips.contains { CFEqual($0, focus) } ? nil : focus
            mixerGroupPath = entry.groupPath
            originalHeaderFocus = retainedHeaderFocus
            self.retainedTrackBindings = retainedTrackBindings
            transport = activity; self.viewport = viewport
            self.viewportPaths = viewportPaths; expectedViewport = viewport
            transportPaths = [playPath, recordPath]
            if let baseline = restorationBaseline {
                // A verified caller-owned effect may end on another already
                // qualified passive focus. Keep the prior restoration duty,
                // never turn the new focus/viewport into the original baseline.
                guard !baseline.lost, baseline.expectedIndex == baseline.originalIndex,
                      baseline.originalIndex == selected, CFEqual(baseline.app, app), baseline.pid == pid,
                      CFEqual(baseline.window, window), baseline.document.utf8.elementsEqual(document.utf8),
                      baseline.title.utf8.elementsEqual(title.utf8), CFEqual(baseline.rail, rail),
                      CFEqual(baseline.mixer, mixer), Self.same(baseline.headers, headers), Self.same(baseline.strips, strips),
                      Self.same(baseline.railPath, railPath), Self.same(baseline.path, path),
                      Self.sameViewport(baseline.viewport, viewport),
                      Self.sameViewport(baseline.expectedViewport, viewport),
                      baseline.viewportPaths.count == viewportPaths.count,
                      zip(baseline.viewportPaths, viewportPaths).allSatisfy({ Self.same($0, $1) }),
                      baseline.transportPaths.count == transportPaths.count,
                      zip(baseline.transportPaths, transportPaths).allSatisfy({ Self.same($0, $1) }),
                      CFEqual(baseline.transport.play, activity.play), CFEqual(baseline.transport.record, activity.record),
                      baseline.transport.isPlaying == activity.isPlaying,
                      baseline.transport.isRecording == activity.isRecording else { return nil }
            }
            if let stackScroll {
                guard CFEqual(stackScroll.mixer, mixer), Self.same(stackScroll.strips, strips) else { return nil }
                originalSelectedChild = stackScroll.selected.first
                expectedSelectedChild = originalSelectedChild
            } else if originalRailFocus != nil {
                // A passive rail focus is never a fallback focus/strip pair.
                // This entry needs this exact Mixer's actual held relationship.
                guard case .observed(let child) = selectedChildRead() else {
                    entryRefused("entry_selected_child")
                    Log.info("association_refusal reason=unverified_relationship step=entry_selected_child", subsystem: "ax")
                    return nil
                }
                originalSelectedChild = child; expectedSelectedChild = child
            }
            entryCheckpoint = "entry_selection"
            guard permitsRead() else { entryRefused(entryCheckpoint ?? "entry_selection"); return nil }
            entryCheckpoint = nil
            let selection = kAXSelectedChildrenAttribute as String
            guard AXHelpers.isAttributeSettable(rail, selection, runtime: logic.ax) == true
                || (allowsMixerGroupEntry && AXHelpers.isAttributeSettable(mixer, selection, runtime: logic.ax) == true)
            else { entryRefused("entry_settable"); return nil }
        }

        private static func entryMixer(focus: AXUIElement, window: AXUIElement,
                                       railPath: [AXUIElement], allowsMixerGroupEntry: Bool,
                                       logic: AXLogicProElements.Runtime,
                                       allowsSelectedChildRailEntry: Bool,
                                       retainedHeaderFocus: OwnedTrackStackObservationNavigation.ReadFocusScope.PassiveHeaderReadFocus?,
                                       retainedMixer: AXUIElement?, enteringGroup: () -> Void) -> (mixer: AXUIElement, groupPath: [AXUIElement]?)? {
            guard allowsSelectedChildRailEntry,
                  railPath.contains(where: { CFEqual($0, focus) }) || retainedHeaderFocus != nil else {
                if allowsMixerGroupEntry, AXHelpers.getRole(focus, runtime: logic.ax) == kAXGroupRole as String {
                    enteringGroup()
                    // The legacy enumeration returns *all* children when none are layout
                    // items. A focused Mixer pane or toolbar would become a fake strip.
                    // Bind the area instead, without asking for focus-moving Help.
                    guard let groupPath = Self.path(focus, to: window, ax: logic.ax) else {
                        Log.info("association_refusal reason=unverified_path step=entry_mixer_group", subsystem: "ax")
                        return nil
                    }
                    guard let area = passiveMixerArea(groupPath, railPath: railPath, window: window, ax: logic.ax) else {
                        Log.info("association_refusal reason=unowned_group step=entry_mixer_group depth=\(groupPath.count)", subsystem: "ax")
                        return nil
                    }
                    return (area, groupPath)
                }
                guard let parent: AXUIElement = AXHelpers.getAttribute(focus, kAXParentAttribute as String,
                    runtime: logic.ax) else { return nil }
                // Only initial whole-project discovery may scan the window.
                // Popup renewal must keep the exact parent without touching Help
                // on unrelated or retired controls during the handoff.
                if let retainedMixer {
                    if CFEqual(parent, retainedMixer) { return (retainedMixer, nil) }
                    // The Inspector can hold keyboard focus here as in the discovery
                    // below: a passive focus witness beside the Mixer already held.
                    guard allowsMixerGroupEntry, allowsSelectedChildRailEntry,
                          let focusPath = Self.path(focus, to: window, ax: logic.ax),
                          Self.isInspectorStrip(focusPath, ax: logic.ax),
                          Self.path(retainedMixer, to: window, ax: logic.ax) != nil else { return nil }
                    return (retainedMixer, focusPath)
                }
                guard allowsMixerGroupEntry else { return (parent, nil) }
                guard let parentRole = AXHelpers.getRole(parent, runtime: logic.ax) else { return nil }
                if parentRole == kAXLayoutAreaRole as String {
                    // This lookup precedes retainAssociation. Asking for Help here
                    // would latch the editing cutoff before the focused strip can
                    // prove its passive fields. The population still checks the owner.
                    let outer = AXHelpers.HelpReadGuard.current
                    guard outer?.stopped != true else { return nil }
                    let noHelp = AXHelpers.HelpReadGuard(allowHelpReads: false, stop: { outer?.stopped == true })
                    let candidate = AXHelpers.HelpReadGuard.$current.withValue(noHelp) {
                        try? AXLogicProElements.shallowOwnedMixerPopulationAreaBinding(
                            in: window, runtime: logic, checking: { try SessionPopulationObservation.requireOwnedAcquisition() })
                    }
                    guard let area = candidate, outer?.stopped != true else { return nil }
                    if CFEqual(parent, area.mixer) { return (area.mixer, nil) }
                    // The Inspector can hold keyboard focus. It is only a passive
                    // focus witness, never the selected-child owner or a pair.
                    guard allowsSelectedChildRailEntry,
                          let focusPath = Self.path(focus, to: window, ax: logic.ax),
                          Self.isInspectorStrip(focusPath, ax: logic.ax) else { return nil }
                    return (area.mixer, focusPath)
                }
                return (parent, nil)
            }
            if let retainedMixer {
                // Renew this already-held native owner, not a whole-window Help
                // discovery through the old census after popup cleanup. The
                // constructor still proves its reciprocal path, complete current
                // strips, rail, selected child, viewport and stopped transport.
                guard Self.path(retainedMixer, to: window, ax: logic.ax) != nil else { return nil }
                return (retainedMixer, nil)
            }
            guard case .found(let mixer) = (try? AXLogicProElements.mixerPopulationAreaLookup(
                in: window, runtime: logic, requiresCompleteAbsence: true,
                checking: { try SessionPopulationObservation.requireOwnedAcquisition() }))?.lookup else { return nil }
            return (mixer, nil)
        }

        private static func isInspectorStrip(_ path: [AXUIElement], ax: AXHelpers.Runtime) -> Bool {
            guard path.count >= 3, AXHelpers.getRole(path[0], runtime: ax) == kAXLayoutItemRole as String,
                  AXHelpers.getRole(path[1], runtime: ax) == kAXLayoutAreaRole as String,
                  let census = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: path[1], runtime: ax)
            else { return false }
            return same(census.strips, [path[0]])
        }

        // The unique Mixer pane or toolbar, or a group beside the held Tracks rail: its legend, or the Tracks
        // contents, which take the focus with a click into the empty Tracks area. The focused group is never
        // a strip witness. Require a reciprocal child from the sibling layout area and preserve this path on
        // every renewal.
        private static func passiveMixerArea(_ groupPath: [AXUIElement], railPath: [AXUIElement],
                                             window: AXUIElement,
                                             ax: AXHelpers.Runtime) -> AXUIElement? {
            func named(_ element: AXUIElement, _ role: String) -> Bool {
                AXHelpers.getRole(element, runtime: ax) == role
                    && AXLocalePolicy.mixerNamedElement.containsNormalized(AXHelpers.getDescription(element, runtime: ax))
            }
            guard case .success(let roots) = AXHelpers.childrenResult(window, runtime: ax) else { return nil }
            let panes = roots.filter { named($0, kAXGroupRole as String) }
            guard panes.count == 1, let pane = panes.first,
                  case .success(let children) = AXHelpers.childrenResult(pane, runtime: ax) else { return nil }
            if groupPath.contains(where: { CFEqual($0, pane) }) {
                guard groupPath.count == 2 || groupPath.count == 3,
                      CFEqual(pane, groupPath[groupPath.count - 2]) else { return nil }
                if groupPath.count == 3 {
                    let toolbars = children.filter { named($0, kAXGroupRole as String) }
                    guard toolbars.count == 1, let toolbar = toolbars.first, CFEqual(toolbar, groupPath[0]) else { return nil }
                }
            } else {
                // The nearest element both paths share has to be a split view: the two stand side by side in it.
                guard let i = groupPath.firstIndex(where: { item in railPath.contains { CFEqual($0, item) } }), i > 0,
                      let k = railPath.firstIndex(where: { CFEqual($0, groupPath[i]) }), k > 0,
                      AXHelpers.getRole(groupPath[i], runtime: ax) == kAXSplitGroupRole as String,
                      same(Array(groupPath[i...]), Array(railPath[k...])) else { return nil }
            }
            let areas = children.filter { named($0, kAXLayoutAreaRole as String) }
            guard areas.count == 1, let area = areas.first,
                  let parent: AXUIElement = AXHelpers.getAttribute(area, kAXParentAttribute as String, runtime: ax),
                  CFEqual(parent, pane) else { return nil }
            return area
        }

        /// #1688: the association's own share of an extended deadline, after the two
        /// rechecks. It is the short transport tier (25 s): the measured 35-track association
        /// completed inside it, and the per-challenge collection end still stops early.
        static let associationAllowance: Duration = .seconds(DeadlineClass.short.seconds)

        private static func exclusiveIndex(_ headers: [AXUIElement], ax: AXHelpers.Runtime) -> Int? {
            let values = headers.map { AXValueExtractors.extractSelectedState($0, runtime: ax) }
            guard values.allSatisfy({ $0 != nil }), values.filter({ $0 == true }).count == 1 else { return nil }
            return values.firstIndex(where: { $0 == true })
        }

        private static func same(_ lhs: [AXUIElement], _ rhs: [AXUIElement]) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { CFEqual($0, $1) }
        }

        static func path(_ mixer: AXUIElement, to window: AXUIElement, ax: AXHelpers.Runtime) -> [AXUIElement]? {
            var path = [mixer]
            // Preserve the status-bearing childrenResult seam of older runtimes.
            guard ax.attributeValuesResult != nil else {
                while !CFEqual(path.last!, window) {
                    guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                          path.count < 32,
                          let parent: AXUIElement = AXHelpers.getAttribute(path.last!, kAXParentAttribute as String, runtime: ax),
                          !path.contains(where: { CFEqual($0, parent) }),
                          case .success(let children) = AXHelpers.childrenResult(parent, runtime: ax),
                          children.filter({ CFEqual($0, path.last!) }).count == 1 else { return nil }
                    path.append(parent)
                }
                return path
            }
            if CFEqual(mixer, window) { return path }
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let firstParent: AXUIElement = AXHelpers.getAttribute(mixer, kAXParentAttribute as String, runtime: ax) else { return nil }
            var parent = firstParent
            while !CFEqual(path.last!, window) {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      path.count < 32,
                      !path.contains(where: { CFEqual($0, parent) }) else { return nil }
                let atWindow = CFEqual(parent, window)
                // Fresh reciprocal witnesses on this original parent, not a
                // cached path or a second hierarchy/name/ordinal lookup. Help
                // remains outside the batch and under its full per-read guard.
                let attributes = atWindow ? [kAXChildrenAttribute as String]
                    : [kAXChildrenAttribute as String, kAXParentAttribute as String]
                let readings = AXHelpers.getNonHelpAttributes(parent, attributes, runtime: ax,
                    permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
                guard case .success(.some(let rawChildren)) = readings[0],
                      CFGetTypeID(rawChildren) == CFArrayGetTypeID(),
                      AXHelpers.decodeChildrenArray(rawChildren).filter({ CFEqual($0, path.last!) }).count == 1 else { return nil }
                path.append(parent)
                if !atWindow {
                    guard case .success(.some(let rawParent)) = readings[1],
                          CFGetTypeID(rawParent) == AXUIElementGetTypeID() else { return nil }
                    parent = unsafeBitCast(rawParent, to: AXUIElement.self)
                }
            }
            return path
        }

        private static func viewport(_ window: AXUIElement, ax: AXHelpers.Runtime,
                                     held: [ViewportControl]? = nil,
                                     onContradiction: () -> Void = {}) -> [ViewportControl]? {
            var sliders: [AXUIElement] = []
            var browsers: [AXUIElement] = []
            let census: AXHelpers.Census
            switch AXLogicProElements.viewportScrollBarCensus(of: window, runtime: ax,
                permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil },
                observingRole: { element, role in
                    if role == kAXSliderRole as String { sliders.append(element) }
                    if role == kAXBrowserRole as String { browsers.append(element) }
                }) {
            case .success(let observed): census = observed
            case .failure(let error) where error.isTransientDuringRebuild: return nil
            case .failure:
                onContradiction()
                return nil
            }
            let libraryBrowsers = browsers.filter {
                AXLocalePolicy.libraryPanelLabel.matches(
                    AXHelpers.getDescription($0, runtime: ax) ?? "", mode: .exactStrict)
            }
            func isInsideLibrary(_ control: AXUIElement) -> Bool {
                guard !libraryBrowsers.isEmpty,
                      let path = Self.path(control, to: window, ax: ax) else { return false }
                return libraryBrowsers.contains { browser in
                    path.contains { CFEqual($0, browser) }
                }
            }
            // Track selection can rebuild the Library browser and all of its
            // scrollbars without moving either the Tracks or Mixer viewport.
            // Keep the exact held non-Library controls strict; a replacement of
            // one of those controls still revokes custody below.
            var controls: [(AXUIElement, String?)] = census.matches
                .filter { !isInsideLibrary($0) }.map { ($0, nil) }
            let zoomLabels = AXLocalePolicy.horizontalZoomSlider.labels + AXLocalePolicy.verticalZoomSlider.labels
            // Discover own zoom controls before navigation. Inspector selection
            // may redraw unrelated sliders; their descriptions cannot revoke
            // custody of an original, reciprocally held viewport control.
            let zooms = held.map { $0.filter { $0.zoomDescription != nil }.map { ($0.element, $0.zoomDescription) } }
                ?? sliders.filter { !isInsideLibrary($0) }.map { ($0, nil as String?) }
            for (slider, heldDescription) in zooms {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                    onContradiction()
                    return nil
                }
                if heldDescription != nil {
                    // A role contradiction sampled by this fresh census is
                    // irreversible; a later role read cannot erase it.
                    guard sliders.filter({ CFEqual($0, slider) }).count == 1,
                          AXHelpers.getRole(slider, runtime: ax) == kAXSliderRole as String else {
                        onContradiction()
                        return nil
                    }
                }
                switch AXHelpers.getAttributeResult(slider, kAXDescriptionAttribute as String,
                    runtime: ax) as Result<AnyObject?, AXHelpers.AXStatusError> {
                case .success(.some(let rawDescription)):
                    guard CFGetTypeID(rawDescription) == CFStringGetTypeID(),
                          let description = rawDescription as? String else {
                        onContradiction()
                        return nil
                    }
                    if let heldDescription {
                        guard description.utf8.elementsEqual(heldDescription.utf8) else {
                            onContradiction()
                            return nil
                        }
                        controls.append((slider, heldDescription))
                    } else if zoomLabels.contains(description) { controls.append((slider, description)) }
                case .success(.none):
                    if heldDescription != nil {
                        onContradiction()
                        return nil
                    }
                case .failure(let error) where error.isDefinitiveAbsence:
                    if heldDescription != nil {
                        onContradiction()
                        return nil
                    }
                case .failure(let error) where error.isTransientDuringRebuild: return nil
                default:
                    onContradiction()
                    return nil
                }
            }
            var result: [ViewportControl] = []
            for (control, description) in controls {
                switch AXHelpers.getAttributeResult(control, kAXValueAttribute as String,
                    runtime: ax) as Result<NSNumber?, AXHelpers.AXStatusError> {
                case .success(.some(let value)) where value.doubleValue.isFinite:
                    result.append((control, value.doubleValue, description))
                case .failure(let error) where error.isTransientDuringRebuild: return nil
                default:
                    onContradiction()
                    return nil
                }
            }
            return result
        }

        private static func viewportPaths(_ viewport: [ViewportControl], window: AXUIElement,
                                          ax: AXHelpers.Runtime) -> [[AXUIElement]]? {
            var paths: [[AXUIElement]] = []
            for (control, _, _) in viewport {
                guard let path = Self.path(control, to: window, ax: ax) else { return nil }
                paths.append(path)
            }
            return paths
        }

        private static func sameViewport(_ lhs: [ViewportControl], _ rhs: [ViewportControl],
                                         includingValues: Bool = true) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
                CFEqual($0.0, $1.0) && $0.2 == $1.2 && (!includingValues || $0.1 == $1.1)
            }
        }

        private func observedCurrentViewport() -> [ViewportControl]? {
            guard let current = Self.viewport(window, ax: logic.ax, held: viewport,
                    onContradiction: { lost = true }) else { return nil }
            guard Self.sameViewport(current, viewport, includingValues: false),
                  let paths = Self.viewportPaths(current, window: window, ax: logic.ax),
                  paths.count == viewportPaths.count,
                  zip(paths, viewportPaths).allSatisfy({ Self.same($0, $1) }) else {
                lost = true
                return nil
            }
            return current
        }

        private func currentViewport() -> [ViewportControl]? {
            guard let current = observedCurrentViewport() else {
                lost = true
                return nil
            }
            return current
        }

        /// Logic can briefly return AXCannotComplete for the viewport census
        /// while an owned track-selection rebuild is settling. Retry only that
        /// status: observedCurrentViewport marks every positive identity, path,
        /// role or value contradiction as lost before returning nil.
        private func selectionEntryViewport(
            referenceIsCurrent: @Sendable () async -> Bool,
            stoppingWhen stop: @Sendable () -> Bool
        ) async -> [ViewportControl]? {
            if let current = observedCurrentViewport() { return current }
            guard !lost else { return nil }
            for delay in Self.selectionSettlementDelays {
                guard !stop(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
                do { try await Task.sleep(for: delay) } catch { return nil }
                guard !stop(), await referenceIsCurrent(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
                if let current = observedCurrentViewport() { return current }
                guard !lost else { return nil }
            }
            return nil
        }

        private func currentWindowScopeMatches() -> Bool {
            guard logic.ax.attributeValuesResult != nil else {
                guard AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
                      case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic)
                else { return false }
                return document.utf8.elementsEqual(currentDocument.utf8)
            }
            // Fresh values from this exact held window, not an earlier scope
            // receipt. The separate final Document/PID/deadline bookend remains.
            let values = AXHelpers.getNonHelpAttributes(window,
                [kAXTitleAttribute, kAXDocumentAttribute] as [String], runtime: logic.ax,
                permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
            guard case .success(.some(let rawTitle)) = values[0], CFGetTypeID(rawTitle) == CFStringGetTypeID(),
                  let currentTitle = rawTitle as? String, currentTitle.utf8.elementsEqual(title.utf8),
                  case .success(.some(let rawDocument)) = values[1], CFGetTypeID(rawDocument) == CFStringGetTypeID(),
                  let currentDocument = rawDocument as? String else { return false }
            return document.utf8.elementsEqual(currentDocument.utf8)
        }

        private func applicationIsCurrent() -> Bool {
            logic.logicProPID() == pid && (!requiresFrontmost || logic.focusedApplicationPID() == pid)
        }

        private func owned(checkingAssociation: Bool = true, ownedPopup: AXUIElement? = nil,
                           checkingStoppedTransport: Bool = true,
                           nativeOutputSource: AXMixerStripBinding.Binding? = nil) -> Bool {
            func railMatches() -> Bool {
                guard checkingAssociation else { return true }
                guard let currentRailPath = Self.path(rail, to: window, ax: logic.ax), Self.same(railPath, currentRailPath) else {
                    Log.info("Association population refused: field=rail_path", subsystem: "ax")
                    return false
                }
                guard case .success(let currentHeaders) = AXHelpers.childrenResult(rail, runtime: logic.ax) else {
                    Log.info("Association population refused: field=rail_children_unreadable", subsystem: "ax")
                    return false
                }
                guard currentHeaders.count == headers.count else {
                    Log.info("Association population refused: field=track_count expected=\(headers.count) actual=\(currentHeaders.count)", subsystem: "ax")
                    return false
                }
                if let i = headers.indices.first(where: { !CFEqual(headers[$0], currentHeaders[$0]) }) {
                    let field = currentHeaders.contains { CFEqual($0, headers[i]) } ? "track_order" : "track_owner"
                    Log.info("Association population refused: field=\(field)[\(i)]", subsystem: "ax")
                    return false
                }
                return true
            }
            func stripCustodyMatches() -> Bool {
                if checkingAssociation || originalRailFocus != nil {
                    // Inspect the same census used by the complete-read helper;
                    // diagnostics must not obtain a second, different sample.
                    guard let current = AXLogicProElements.stripEnumeration(in: mixer, runtime: logic.ax) else {
                        Log.info("Held Mixer census refused: children_unreadable", subsystem: "ax")
                        return false
                    }
                    guard current.unreadableChildren == 0 else {
                        Log.info("Held Mixer census refused: unreadable_roles=\(current.unreadableChildren), expected_count=\(strips.count), observed_count=\(current.strips.count)", subsystem: "ax")
                        return false
                    }
                    if !Self.same(strips, current.strips) { adoptSelectedStrip(current.strips) }
                    if !Self.same(strips, current.strips) { adoptRedrawnCensus(current.strips, ownedPopup: ownedPopup) }
                    guard Self.same(strips, current.strips) else {
                        let missing = strips.indices.filter { index in
                            !current.strips.contains { CFEqual(strips[index], $0) }
                        }
                        let unexpected = current.strips.indices.filter { index in
                            !strips.contains { CFEqual(current.strips[index], $0) }
                        }
                        let reordered = strips.indices.filter { index in
                            index < current.strips.count && !CFEqual(strips[index], current.strips[index])
                        }
                        let original = originalSelectedChild ?? originalFocus
                        let originalCount = current.strips.filter { CFEqual($0, original) }.count
                        let expectedCount = current.strips.filter { CFEqual($0, expectedSelectedChild ?? expectedFocus) }.count
                        Log.info("Held Mixer census refused: population_mismatch, expected_count=\(strips.count), observed_count=\(current.strips.count), missing_indices=\(missing), unexpected_indices=\(unexpected), changed_positions=\(reordered), original_member_count=\(originalCount), expected_member_count=\(expectedCount)", subsystem: "ax")
                        return false
                    }
                    return true
                }
                // A focus-moving read is not a rail-selection capability.
                // Renew this exact focus's reciprocal Mixer membership only;
                // never adopt another strip by name or position.
                guard case .success(let children) = AXHelpers.childrenResult(mixer, runtime: logic.ax),
                      children.filter({ CFEqual($0, expectedFocus) }).count == 1,
                      let parent: AXUIElement = AXHelpers.getAttribute(expectedFocus, kAXParentAttribute as String, runtime: logic.ax) else { return false }
                return CFEqual(parent, mixer)
            }
            guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  retainedTrackBindings?.allSatisfy({ $0.exposure?.isCurrent ?? true }) ?? true,
                  applicationIsCurrent(),
                  let currentApp = AXLogicProElements.appRoot(runtime: logic), CFEqual(app, currentApp) else {
                Log.info("Held association ownership refused: process or acquisition (already_lost=\(lost), logic_pid=\(logic.logicProPID() == pid), focused_pid=\(logic.focusedApplicationPID().map { "\($0)" } ?? "unread"), acquired=\((try? SessionPopulationObservation.requireOwnedAcquisition()) != nil))", subsystem: "ax")
                return lose()
            }
            let application = AXHelpers.getNonHelpAttributes(app,
                [kAXFrontmostAttribute, kAXWindowsAttribute, kAXMainWindowAttribute, kAXFocusedWindowAttribute] as [String],
                runtime: logic.ax, permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
            let isFrontmost: Bool
            if case .success(.some(let frontmost)) = application[0] { isFrontmost = frontmost as? Bool == true }
            else { isFrontmost = false }
            guard !requiresFrontmost || isFrontmost,
                  case .success(.some(let windowValues)) = application[1],
                  case .success(let windows) = AXHelpers.projectChildrenStatus(.success, windowValues),
                  case .success(.some(let mainValue)) = application[2], CFGetTypeID(mainValue) == AXUIElementGetTypeID() else {
                let states = application.map { reading -> String in
                    switch reading {
                    case .success(.some(let value)): return "type:\(CFGetTypeID(value))"
                    case .success(.none): return "absent"
                    case .failure(let error): return "AX:\(error.raw)"
                    }
                }.joined(separator: ",")
                Log.info("Held association ownership refused: application window attributes [\(states)]", subsystem: "ax")
                return lose()
            }
            let main = unsafeBitCast(mainValue, to: AXUIElement.self)
            let focusedWindowMatches: Bool
            if AccessibilityChannel.routingFocusedWindowMatches(application[3],
                window: window, ownedPopup: ownedPopup, mixer: mixer, runtime: logic.ax) {
                focusedWindowMatches = true
            } else if case .failure(let error) = application[3], error.raw == AXError.noValue.rawValue,
                      let root = ownedPopup, let source = nativeOutputSource {
                // Like the ordinary menu's measured AXNoValue, this exact
                // response needs a fresh reciprocal native popup/source proof.
                // Missing, unreadable and foreign windows gain no exception.
                focusedWindowMatches = nativeOutputPopupMatches(root, source: source)
            } else {
                focusedWindowMatches = false
            }
            guard
                  windows.filter({ CFEqual($0, window) }).count == 1,
                  CFEqual(main, window), focusedWindowMatches else {
                let focusedReading: String
                switch application[3] {
                case .failure(let error): focusedReading = "AX:\(error.raw)"
                case .success(.none): focusedReading = "absent"
                case .success(.some(let value)): focusedReading = "type:\(CFGetTypeID(value))"
                }
                Log.info("Held association ownership refused: window/dialog (main=\(CFEqual(main, window)), focused=\(focusedWindowMatches), reading=\(focusedReading))", subsystem: "ax")
                return lose()
            }
            func refuseWindowScope(_ checkpoint: String) -> Bool {
                let acquisition: String
                do {
                    try SessionPopulationObservation.requireOwnedAcquisition()
                    acquisition = "current"
                } catch { acquisition = String(describing: error) }
                Log.info("Held association ownership refused: checkpoint=\(checkpoint), acquisition=\(acquisition)", subsystem: "ax")
                lost = true
                return false
            }
            guard currentWindowScopeMatches() else { return refuseWindowScope("window_scope") }
            // dialogPresent delegates to this same read. Preserve its existing
            // position after window scope, and retain the actual refusal reason.
            let dialogReason = AXLogicProElements.dialogPresenceReason(runtime: logic,
                renewingRetiredNonMainWindowCensusAround: window)
            guard !dialogReason.isBlocked else { return refuseWindowScope("dialog_" + dialogReason.rawValue) }
            guard railMatches() else {
                Log.info("Held association ownership refused: original rail census", subsystem: "ax")
                return lose()
            }
            guard let currentPath = Self.path(mixer, to: window, ax: logic.ax), Self.same(path, currentPath) else {
                Log.info("Held association ownership refused: original Mixer path", subsystem: "ax")
                return lose()
            }
            guard stripCustodyMatches() else {
                Log.info("Held association ownership refused: original Mixer strip census", subsystem: "ax")
                return lose()
            }
            guard !checkingStoppedTransport || stoppedTransportPathsMatch() else {
                Log.info("Held association ownership refused: original transport path/value", subsystem: "ax")
                return lose()
            }
            guard case .success(.some(let finalDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  document.utf8.elementsEqual(finalDocument.utf8), logic.logicProPID() == pid,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return refuseWindowScope("final_document") }
            return true
        }

        private func stoppedTransportPathsMatch() -> Bool {
            Self.stoppedTransportPathsMatch(transportPaths, activity: transport, window: window, logic: logic)
        }

        static func stoppedTransportPathsMatch(_ paths: [[AXUIElement]],
            activity: AXLogicProElements.ObservedTransportActivity, window: AXUIElement,
            logic: AXLogicProElements.Runtime) -> Bool {
            guard paths.count == 2, !CFEqual(activity.play, activity.record),
                  paths.allSatisfy({ (2...32).contains($0.count) && CFEqual($0[$0.count - 1], window)
                      && $0.contains(where: { CFEqual($0, activity.controlBar) }) }),
                  CFEqual(paths[0][0], activity.play), CFEqual(paths[1][0], activity.record) else { return false }
            do { try SessionPopulationObservation.requireOwnedAcquisition() }
            catch {
                Log.info("Routing transport acquisition refused: \(error)", subsystem: "ax")
                return false
            }
            var edges: [(child: AXUIElement, parent: AXUIElement)] = []
            var parents: [AXUIElement] = []
            for path in paths {
                for index in path.indices {
                    guard !path[..<index].contains(where: { CFEqual($0, path[index]) }) else { return false }
                    guard index + 1 < path.count else { continue }
                    let child = path[index], parent = path[index + 1]
                    if let prior = edges.first(where: { CFEqual($0.child, child) }) {
                        guard CFEqual(prior.parent, parent) else { return false }
                    } else { edges.append((child, parent)) }
                    if !parents.contains(where: { CFEqual($0, parent) }) { parents.append(parent) }
                }
            }
            func distanceToWindow(_ parent: AXUIElement) -> Int {
                paths.compactMap { path in
                    path.firstIndex(where: { CFEqual($0, parent) }).map { path.count - $0 }
                }.max() ?? 0
            }
            // Read each separate branch before its shared ancestors. Otherwise
            // a later branch read could invalidate an already sampled parent.
            parents.sort { distanceToWindow($0) > distanceToWindow($1) }
            func acquired() -> Bool { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil }
            func controlsCurrent() -> Bool {
                for held in paths {
                    let attributes = AXHelpers.getNonHelpAttributes(held[0],
                        [kAXRoleAttribute, kAXValueAttribute, kAXParentAttribute] as [String],
                        runtime: logic.ax, permittingRead: acquired)
                    guard case .success(.some(let role)) = attributes[0], role as? String == kAXCheckBoxRole as String,
                          case .success(.some(let rawValue)) = attributes[1], let value = rawValue as? NSNumber,
                          value == 0,
                          case .success(.some(let rawParent)) = attributes[2],
                          CFGetTypeID(rawParent) == AXUIElementGetTypeID(),
                          CFEqual(unsafeBitCast(rawParent, to: AXUIElement.self), held[1]) else { return false }
                }
                return acquired()
            }
            guard controlsCurrent() else { return false }
            // One fresh reciprocal census per shared ancestor, confined to this
            // decision. Neither a stored path nor a repeated Play/Record caption
            // grants membership. Every original edge must still agree, including
            // when reading the second control changed the first one's custody.
            for parent in parents {
                let children: [AXUIElement]
                let next: AXUIElement?
                if logic.ax.attributeValuesResult != nil {
                    let attributes = CFEqual(parent, window) ? [kAXChildrenAttribute as String]
                        : [kAXChildrenAttribute as String, kAXParentAttribute as String]
                    let reads = AXHelpers.getNonHelpAttributes(parent, attributes, runtime: logic.ax,
                        permittingRead: acquired)
                    guard case .success(.some(let rawChildren)) = reads[0],
                          case .success(let observed) = AXHelpers.projectChildrenStatus(.success, rawChildren)
                    else { return false }
                    children = observed
                    if CFEqual(parent, window) { next = nil }
                    else {
                        guard case .success(.some(let rawParent)) = reads[1],
                              CFGetTypeID(rawParent) == AXUIElementGetTypeID() else { return false }
                        next = unsafeBitCast(rawParent, to: AXUIElement.self)
                    }
                } else {
                    // Older injected runtimes retain their status-bearing
                    // childrenResult seam; do not bridge an unread to absence.
                    guard acquired(), case .success(let observed) = AXHelpers.childrenResult(parent, runtime: logic.ax) else { return false }
                    children = observed
                    if CFEqual(parent, window) { next = nil }
                    else {
                        guard acquired(), let observed: AXUIElement = AXHelpers.getAttribute(parent,
                            kAXParentAttribute as String, runtime: logic.ax) else { return false }
                        next = observed
                    }
                }
                guard edges.filter({ CFEqual($0.parent, parent) }).allSatisfy({ edge in
                    children.filter({ CFEqual($0, edge.child) }).count == 1
                }) else { return false }
                if !CFEqual(parent, window) {
                    guard let expected = edges.first(where: { CFEqual($0.child, parent) }),
                          let next, CFEqual(next, expected.parent) else { return false }
                }
            }
            // Parent/children reads may themselves change a leaf or its stopped
            // value. Corroborate both original controls after the deciding census.
            return controlsCurrent()
        }

        /// The coupled writer already owns its editor. Renew this proof's
        /// complete original source paths/census and stopped controls, never
        /// passive-focus permission, stored values or globally rediscovered rows.
        func permitsCoupledEditorTransportRead(pair: Pair) -> Bool {
            func originalSourceStillHeld() -> Bool {
                guard let role = AXHelpers.getRole(rail, runtime: logic.ax),
                      [kAXGroupRole, kAXListRole, kAXScrollAreaRole].contains(where: { role == $0 as String }),
                      case .read(let currentHeaders) = AXLogicProElements.enumerateTrackHeaderRows(
                    in: rail, runtime: logic.ax) else {
                    lost = true; pair.track.exposure?.end(); return false
                }
                // Feed the actual strict enumeration to the original exposures.
                // A sampled missing acquired header cannot recover on a reread.
                pair.track.exposure?.observeHeaders(currentHeaders)
                retainedTrackBindings?.forEach { $0.exposure?.observeHeaders(currentHeaders) }
                guard Self.same(headers, currentHeaders),
                      owned(checkingStoppedTransport: false) else {
                    lost = true; pair.track.exposure?.end(); return false
                }
                return true
            }
            guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  CFEqual(pair.track.window, window), CFEqual(pair.strip.window, window),
                  CFEqual(pair.strip.mixer, mixer),
                  pair.track.document.utf8.elementsEqual(document.utf8),
                  pair.strip.document.utf8.elementsEqual(document.utf8),
                  headers.filter({ CFEqual($0, pair.track.header) }).count == 1,
                  strips.filter({ CFEqual($0, pair.strip.strip) }).count == 1,
                  logic.logicProPID() == pid, logic.focusedApplicationPID() == pid,
                  pair.track.runtime.logicProPID() == pid,
                  let currentApp = AXLogicProElements.appRoot(runtime: pair.track.runtime), CFEqual(currentApp, app),
                  case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  currentDocument.utf8.elementsEqual(document.utf8), stoppedTransportPathsMatch(),
                  // One fresh uniqueness census still rejects an added competing bar,
                  // including one appearing during the deciding Play/Record reads.
                  let currentBar = AXLogicProElements.getControlBar(in: window, runtime: logic.ax),
                  CFEqual(currentBar, transport.controlBar),
                  // Match the original editor guard's ordering: source custody
                  // is decided after the transport reads, not before them.
                  pair.track.exposure?.isCurrent ?? true,
                  originalSourceStillHeld(),
                  pair.track.exposure?.isCurrent ?? true,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            return true
        }

        func retainsOriginalHeaderCarrier(_ binding: AXTrackBinding.Binding) -> Bool {
            !lost && CFEqual(binding.window, window)
                && binding.document.utf8.elementsEqual(document.utf8)
                && headers.filter({ CFEqual($0, binding.header) }).count == 1
        }

        /// Role metadata only; current membership still requires the original
        /// header's native bookends and the final passive permission check.
        func originalMixerRoleStillHeld() -> Bool {
            guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            guard AXLogicProElements.isMixerContainerRole(AXHelpers.getRole(mixer, runtime: logic.ax)) else {
                lost = true
                return false
            }
            return true
        }

        /// Fresh identity metadata for this already-admitted native Mixer only.
        /// It grants no Help, popup, selection, inverse or reference permission.
        func readOriginalMixerIndex(for binding: AXMixerStripBinding.Binding,
                                    ownedPopup: AXUIElement? = nil) -> Int? {
            guard !lost, CFEqual(binding.window, window), CFEqual(binding.mixer, mixer),
                  binding.document.utf8.elementsEqual(document.utf8),
                  strips.filter({ CFEqual($0, binding.strip) }).count == 1,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
            guard AXLogicProElements.isMixerContainerRole(AXHelpers.getRole(mixer, runtime: logic.ax)),
                  let railRole = AXHelpers.getRole(rail, runtime: logic.ax),
                  [kAXGroupRole, kAXListRole, kAXScrollAreaRole, kAXOutlineRole, kAXTableRole]
                    .contains(where: { railRole == $0 as String }),
                  case .read(let currentHeaders) = AXLogicProElements.enumerateTrackHeaderRows(in: rail,
                    runtime: logic.ax) else { lost = true; return nil }
            retainedTrackBindings?.forEach { $0.exposure?.observeHeaders(currentHeaders) }
            guard Self.same(headers, currentHeaders),
                  let current = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: logic.ax),
                  // owned() binds a redraw of the same strips; the given binding is then no member.
                  owned(ownedPopup: ownedPopup), Self.same(strips, current.strips),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                lost = true; return nil
            }
            redrawAwaitsProof = false
            let matching = current.strips.indices.filter { CFEqual(current.strips[$0], binding.strip) }
            return matching.count == 1 ? matching[0] : nil
        }

        /// Identity-only sampling of this already-observed native rail. It grants
        /// no Help, selection, popup, inverse or publication permission.
        func readOriginalHeaderPopulation(for binding: AXTrackBinding.Binding,
            requiringPassiveRead: Bool = false, ownedPopup: AXUIElement? = nil,
            observingPopulation: ([AXUIElement]) -> Void) -> [AXUIElement]? {
            guard !requiringPassiveRead || ownedPopup == nil, retainsOriginalHeaderCarrier(binding),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
            guard let role = AXHelpers.getRole(rail, runtime: logic.ax),
                  [kAXGroupRole, kAXListRole, kAXScrollAreaRole, kAXOutlineRole, kAXTableRole]
                    .contains(where: { role == $0 as String }),
                  case .read(let current) = AXLogicProElements.enumerateTrackHeaderRows(in: rail, runtime: logic.ax) else {
                lost = true; binding.exposure?.end(); return nil
            }
            // Consume the actual sample even when later ownership fails. A
            // restored census cannot revive a previously retired binding.
            observingPopulation(current)
            binding.exposure?.observeHeaders(current)
            retainedTrackBindings?.forEach { $0.exposure?.observeHeaders(current) }
            guard Self.same(headers, current),
                  // Only the final original-header identity bookend also
                  // requests passive permission. Close its binding window and
                  // document before the final full ownership/focus checks.
                  !requiringPassiveRead || (binding.currentWindowAndDocumentMatch() && passiveReadBegins()),
                  owned(ownedPopup: ownedPopup), !requiringPassiveRead || passiveReadEnds(),
                  binding.exposure?.isCurrent ?? true,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                lost = true; binding.exposure?.end(); return nil
            }
            return current
        }

        /// Only this explicit association observation uses this request-local focus scope.
        /// It does not itself read Help, and cannot admit an editor, key event or
        /// unheld strip. Requested-strip Help remains under its existing guard.
        /// What can change under one long sample and would make its next Help read wrong: the
        /// focus, the selected strip, the front window and its document.
        struct SampleWitness: @unchecked Sendable {
            fileprivate let focus: AXUIElement
            fileprivate let selected: [AXUIElement]
        }

        /// Taken after a complete proof. Between two complete proofs `holds` is asked before every
        /// Help read; it neither renews nor ends custody.
        func sampleWitness() -> SampleWitness? {
            guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  logic.logicProPID() == pid, logic.focusedApplicationPID() == pid else { return nil }
            let owned = { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil }
            let front = AXHelpers.getNonHelpAttributes(app,
                [kAXFrontmostAttribute, kAXMainWindowAttribute, kAXFocusedUIElementAttribute] as [String],
                runtime: logic.ax, permittingRead: owned)
            guard case .success(.some(let frontmost)) = front[0], frontmost as? Bool == true,
                  case .success(.some(let main)) = front[1], CFEqual(main, window),
                  case .success(.some(let focus)) = front[2], CFGetTypeID(focus) == AXUIElementGetTypeID(),
                  currentWindowScopeMatches() else { return nil }
            var selected: [AXUIElement] = []
            if case .success(.elements(let children)) = AXHelpers.getAXUIElementArrayRead(
                mixer, kAXSelectedChildrenAttribute as String, runtime: logic.ax) { selected = children }
            return .init(focus: unsafeBitCast(focus, to: AXUIElement.self), selected: selected)
        }

        func holds(_ witness: SampleWitness) -> Bool {
            guard let now = sampleWitness() else { return false }
            return CFEqual(now.focus, witness.focus) && Self.same(now.selected, witness.selected)
        }

        func permitsRead() -> Bool {
            // Capability reads do not move focus. Validate complete ownership once,
            // after their bookend, rather than repeating the same population census
            // twice for every caller's guarded AX read. Selection writes also
            // require the final scoped action boundary in select().
            adoptOwnRedraw()
            guard passiveReadBegins() else { return false }
            markEntry("entry_ownership")
            guard owned() else { return false }
            markEntry("entry_final_selection_focus")
            guard passiveReadEnds() else { return false }
            redrawAwaitsProof = false
            return true
        }

        private func passiveSelectionHeld() -> Bool {
            if let stackScroll { return stackScroll.selectionsMatch(logic) }
            return Self.exclusiveIndex(headers, ax: logic.ax) == expectedIndex
        }

        private func passiveReadBegins() -> Bool {
            guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  passiveSelectionHeld() else {
                return lose()
            }
            markEntry("entry_focus")
            return passiveFocusMatches()
        }

        private func passiveReadEnds() -> Bool {
            guard passiveSelectionHeld(),
                  let final: AXUIElement = AXHelpers.getAttribute(app,
                    kAXFocusedUIElementAttribute as String, runtime: logic.ax) else {
                return lose()
            }
            // An acknowledged AXFocused request may land after the passive
            // witness began. It grants no read permission, but the exact
            // retained selected child still owns a cleanup inverse.
            if unobservedPreparedSelectedFocusMatches(final) { return false }
            guard CFEqual(final, expectedFocus), selectedChildCustodyMatches() else {
                return lose()
            }
            return true
        }

        private func nativeOutputPopupMatches(_ root: AXUIElement, source: AXMixerStripBinding.Binding) -> Bool {
            guard AccessibilityChannel.checkedOutputPopupMenus(in: mixer, runtime: logic.ax)?.isEmpty == true,
                  CFEqual(source.window, window), CFEqual(source.mixer, mixer),
                  source.document.utf8.elementsEqual(document.utf8),
                  strips.filter({ CFEqual($0, source.strip) }).count == 1,
                  AccessibilityChannel.currentOutputMenuAssignment(in: root, runtime: logic.ax) == .noOutput,
                  let popup = AccessibilityChannel.NativeOutputReadPopup.read(
                    physical: source, app: app, pid: pid, runtime: logic),
                  CFEqual(popup.root, root) else { return false }
            return true
        }

        func permitsOwnedPopupRead(_ root: AXUIElement, nativeSource: AXMixerStripBinding.Binding? = nil) -> Bool {
            var stage = "original_selection_root_focus", accepted = false
            defer {
                if nativeSource != nil, !accepted {
                    Log.info("Native output popup read refused at \(stage)", subsystem: "ax")
                }
            }
            func popupMatches() -> Bool {
                guard let menus = AccessibilityChannel.checkedOutputPopupMenus(in: mixer, runtime: logic.ax) else { return false }
                if menus.count == 1 { return CFEqual(menus[0], root) }
                // The neutral output's native popup is not a Mixer AX child.
                // An explicit held source, its checked No Output and the existing
                // native window/hit/reciprocal-wrapper reader must all agree.
                guard menus.isEmpty, let source = nativeSource else { return false }
                return nativeOutputPopupMatches(root, source: source)
            }
            func heldRailChildMatches() -> Bool {
                guard originalRailFocus != nil else { return true }
                guard let expectedSelectedChild, case .observed(let child) = selectedChildRead(),
                      CFEqual(child, expectedSelectedChild),
                      Self.exclusiveIndex(headers, ax: logic.ax) == expectedIndex else { return lose() }
                return true
            }
            // This is not a general editor exemption or a new association. Keep
            // the original complete census and exclusive selection; only allow
            // its reciprocal search field or the original app of a checked
            // native neutral popup, in addition to the original passive strip.
            guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  Self.exclusiveIndex(headers, ax: logic.ax) == expectedIndex,
                  popupMatches(),
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax)
            else {
                Log.info("Input popup ownership refused: original selection/root/focus", subsystem: "ax")
                return lose()
            }
            stage = "original_passive_metadata"
            guard passiveAssociationFocusMatches(expectedFocus), heldRailChildMatches() else {
                Log.info("Input popup ownership refused: original passive association metadata", subsystem: "ax")
                return false
            }
            // Some owned popups keep the original passive strip focused. Its
            // existing full witness also handles native zero insertion metadata;
            // do not classify that qualified strip as an arbitrary editor.
            if CFEqual(focus, expectedFocus) {
                stage = "passive_focus_ownership"
                guard passiveFocusMatches(), owned(ownedPopup: root, nativeOutputSource: nativeSource),
                      Self.exclusiveIndex(headers, ax: logic.ax) == expectedIndex,
                      let final: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                      CFEqual(final, expectedFocus), heldRailChildMatches(), passiveAssociationFocusMatches(expectedFocus),
                      let afterChild: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                      CFEqual(afterChild, expectedFocus),
                      nativeSource == nil || popupMatches() else { return lose() }
                accepted = true
                return true
            }
            let focusRole = AXHelpers.getRole(focus, runtime: logic.ax)
            stage = "search_field_role_\(focusRole ?? "unread")"
            if nativeSource != nil, focusRole == kAXApplicationRole as String, CFEqual(focus, app) {
                // The native neutral popup can report its original application
                // as focused instead of an AX search field. Only this existing
                // checked native window/root/source proof qualifies that exact CF;
                // an arbitrary application or ordinary menu gains no exemption.
                stage = "native_application_focus"
                guard AccessibilityChannel.checkedOutputPopupMenus(in: mixer, runtime: logic.ax)?.isEmpty == true,
                      popupMatches() else { return lose() }
            } else {
                guard focusRole == kAXTextFieldRole as String,
                      case .success(let rows) = AXHelpers.childrenResult(root, runtime: logic.ax),
                      let parent: AXUIElement = AXHelpers.getAttribute(focus, kAXParentAttribute as String, runtime: logic.ax)
                else { return lose() }
                if CFEqual(parent, root) {
                    stage = "direct_search_field_membership"
                    guard rows.filter({ CFEqual($0, focus) }).count == 1 else { return lose() }
                } else {
                    stage = "nested_search_field_membership"
                    guard rows.filter({ CFEqual($0, parent) }).count == 1,
                          let role = AXHelpers.getRole(parent, runtime: logic.ax),
                          role == kAXGroupRole as String || role == "AXMenuItem",
                          let parentRoot: AXUIElement = AXHelpers.getAttribute(parent, kAXParentAttribute as String, runtime: logic.ax),
                          CFEqual(parentRoot, root),
                          case .success(let children) = AXHelpers.childrenResult(parent, runtime: logic.ax),
                          children.filter({ CFEqual($0, focus) }).count == 1 else { return lose() }
                }
            }
            stage = "search_field_popup_bookend"
            guard popupMatches(),
                  let final: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(final, focus) else {
                Log.info("Input popup ownership refused: reciprocal focus/root", subsystem: "ax")
                return lose()
            }
            stage = "complete_native_ownership"
            guard owned(ownedPopup: root, nativeOutputSource: nativeSource) else {
                Log.info("Input popup ownership refused: full association custody", subsystem: "ax")
                return false
            }
            stage = "final_native_focus"
            guard
                  Self.exclusiveIndex(headers, ax: logic.ax) == expectedIndex,
                  heldRailChildMatches(), passiveAssociationFocusMatches(expectedFocus),
                  currentWindowScopeMatches(), logic.logicProPID() == pid,
                  logic.focusedApplicationPID() == pid,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let afterChild: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  CFEqual(afterChild, focus) else { return lose() }
            accepted = true
            return true
        }

        /// Only ReadFocusScope uses this witness. Full exclusive-selection and
        /// population custody still authorize every association action, inverse
        /// and publication. Passive Help never acquires that authority.
        func permitsPassiveFocusRead() -> Bool {
            // passiveFocusMatches distinguishes an exact delayed preparation
            // endpoint from foreign focus. Both refuse the read, but only the
            // latter retires cleanup custody.
            guard passiveFocusMatches() else { return false }
            guard owned(checkingAssociation: false) else { return lose() }
            // Fresh final values from this original app, not owned()'s earlier
            // sample. Help still asks the complete proof before every real read.
            let finalApp = AXHelpers.getNonHelpAttributes(app,
                [kAXFocusedUIElementAttribute, kAXMainWindowAttribute, kAXFocusedWindowAttribute] as [String],
                runtime: logic.ax, permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
            guard case .success(.some(let rawFocus)) = finalApp[0], CFGetTypeID(rawFocus) == AXUIElementGetTypeID(),
                  case .success(.some(let rawMain)) = finalApp[1], CFGetTypeID(rawMain) == AXUIElementGetTypeID(),
                  case .success(.some(let rawWindow)) = finalApp[2], CFGetTypeID(rawWindow) == AXUIElementGetTypeID() else {
                return lose()
            }
            let final = unsafeBitCast(rawFocus, to: AXUIElement.self)
            let main = unsafeBitCast(rawMain, to: AXUIElement.self)
            let focusedWindow = unsafeBitCast(rawWindow, to: AXUIElement.self)
            if unobservedPreparedSelectedFocusMatches(final) { return false }
            guard
                  CFEqual(final, expectedFocus),
                  CFEqual(main, window),
                  CFEqual(focusedWindow, window),
                  case .success(.some(let finalDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
                  document.utf8.elementsEqual(finalDocument.utf8), logic.logicProPID() == pid,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return lose() }
            return true
        }

        private func passiveFocusMatches() -> Bool {
            guard !lost, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let focus: AXUIElement = AXHelpers.getAttribute(app,
                    kAXFocusedUIElementAttribute as String, runtime: logic.ax) else {
                return lose()
            }
            if unobservedPreparedSelectedFocusMatches(focus) { return false }
            guard CFEqual(focus, expectedFocus) else {
                Log.info("Held association ownership refused: focus moved (to_held_strip=\(strips.firstIndex { CFEqual($0, focus) } ?? -1), to_window=\(CFEqual(focus, window)))", subsystem: "ax")
                return lose()
            }
            return passiveAssociationFocusMatches(focus)
        }

        private func unobservedPreparedSelectedFocusMatches(_ focus: AXUIElement) -> Bool {
            preparedPopulationFocusRestorationPending
                && !preparedPopulationFocusIsActive
                && expectedIndex == originalIndex
                && CFEqual(expectedFocus, originalFocus)
                && expectedSelectedChild.map({ CFEqual(focus, $0) }) == true
        }

        private func passiveAssociationFocusMatches(_ focus: AXUIElement) -> Bool {
            if strips.contains(where: { CFEqual($0, focus) }) {
                return passiveStripMatches(focus)
            }
            markEntry("entry_passive_rail_or_window")
            if CFEqual(focus, window) {
                // Logic can leave keyboard focus on the exact project window
                // while the Track rail owns selection and the reciprocal Mixer
                // selected child carries the relationship. Identity alone is
                // not enough: keep the native window role and original rail
                // path here; selectedChildCustodyMatches() immediately renews
                // main/focused-window, title/document, PID, census and lease.
                guard AXHelpers.getRole(focus, runtime: logic.ax) == kAXWindowRole as String,
                      let currentPath = Self.path(rail, to: window, ax: logic.ax),
                      Self.same(railPath, currentPath),
                      currentPath.contains(where: { CFEqual($0, focus) }) else {
                    return lose()
                }
                return true
            }
            if let originalHeaderFocus, CFEqual(focus, originalHeaderFocus.focus) {
                // This witness only corroborates the retained numeric name's
                // nonediting physical custody. Full rail/selection/relationship
                // ownership still governs every challenge and its inverse.
                guard originalRailFocus.map({ CFEqual($0, focus) }) == true,
                      expectedSelectedChild != nil, originalHeaderFocus.permits() else { return lose() }
                return true
            }
            if let mixerGroupPath, CFEqual(focus, originalFocus),
               AXHelpers.getRole(focus, runtime: logic.ax) == kAXLayoutItemRole as String {
                guard expectedSelectedChild != nil, let current = Self.path(focus, to: window, ax: logic.ax),
                      Self.same(current, mixerGroupPath), Self.isInspectorStrip(current, ax: logic.ax)
                else { return lose() }
                return passiveStripFieldsMatch(focus)
            }
            guard let originalRailFocus, CFEqual(focus, originalRailFocus), expectedSelectedChild != nil,
                  let role = AXHelpers.getRole(focus, runtime: logic.ax),
                  [kAXGroupRole as String, kAXListRole as String, kAXLayoutAreaRole as String].contains(role),
                  AXHelpers.isAttributeSettable(focus, kAXValueAttribute as String, runtime: logic.ax) == false
            else { return lose() }
            if let mixerGroupPath {
                markEntry("entry_mixer_group_renewal")
                guard CFEqual(focus, originalFocus), let child = expectedSelectedChild,
                      AXHelpers.getRole(child, runtime: logic.ax) == kAXLayoutItemRole as String,
                      let current = Self.path(focus, to: window, ax: logic.ax), Self.same(current, mixerGroupPath),
                      let currentRail = Self.path(rail, to: window, ax: logic.ax), Self.same(currentRail, railPath),
                      let area = Self.passiveMixerArea(current, railPath: currentRail, window: window, ax: logic.ax),
                      CFEqual(area, mixer) else { return lose() }
            } else {
                guard let currentPath = Self.path(rail, to: window, ax: logic.ax), Self.same(railPath, currentPath),
                      currentPath.contains(where: { CFEqual($0, focus) }) else { return lose() }
            }
            let attributes = [kAXValueAttribute, kAXSelectedTextAttribute,
                              kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute] as [String]
            let readings = AXHelpers.getNonHelpAttributes(focus, attributes, runtime: logic.ax,
                permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
            // Unlike the already-qualified passive strip, a passive container gets
            // no zero-insertion/editor exception and no settable focus cleanup.
            for (attribute, reading) in zip(attributes, readings) {
                if entryCheckpoint != nil { markEntry("entry_container_" + attribute) }
                guard case .failure(let error) = reading, error.isDefinitiveAbsence else { return lose() }
            }
            return true
        }

        private func passiveStripMatches(_ focus: AXUIElement) -> Bool {
            markEntry("entry_strip_membership")
            guard strips.filter({ CFEqual($0, focus) }).count == 1 else { return lose() }
            return passiveStripFieldsMatch(focus)
        }

        private func passiveStripFieldsMatch(_ focus: AXUIElement) -> Bool {
            markEntry("entry_strip_role")
            let role: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(focus, kAXRoleAttribute as String, runtime: logic.ax)
            guard case .success(.some(let observed)) = role, observed == kAXLayoutItemRole as String else {
                let live = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: logic.ax)?.strips
                Log.info("Focused strip refused: role=\(role) held=\(strips.firstIndex { CFEqual($0, focus) } ?? -1) "
                    + "live=\(live?.firstIndex { CFEqual($0, focus) } ?? -1) of \(live?.count ?? -1)", subsystem: "ax")
                return lose()
            }
            markEntry("entry_strip_value_settable")
            guard AXHelpers.isAttributeSettable(focus, kAXValueAttribute as String, runtime: logic.ax) == false
            else { return lose() }
            let attributes = [kAXValueAttribute, kAXSelectedTextAttribute,
                              kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute] as [String]
            let readings = AXHelpers.getNonHelpAttributes(focus, attributes, runtime: logic.ax,
                permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
            for (attribute, reading) in zip(attributes, readings) {
                if entryCheckpoint != nil { markEntry("entry_strip_" + attribute) }
                switch reading {
                case .failure(let error) where error.isDefinitiveAbsence: continue
                case .success(.some(let value)):
                    guard attribute == kAXNumberOfCharactersAttribute as String || attribute == kAXInsertionPointLineNumberAttribute as String,
                          CFGetTypeID(value) == CFNumberGetTypeID(), let number = value as? NSNumber,
                          number.doubleValue == 0 else { return lose() }
                default: return lose()
                }
            }
            return true
        }

        private typealias SelectedChildRead = AXMixerStripBinding.SelectedChildRead

        /// A relationship supplied by this exact Mixer owner, not a strip ordinal
        /// or name join. Individual strip AXSelected booleans are not equivalent.
        private func selectedChildRead() -> SelectedChildRead {
            AXMixerStripBinding.selectedChildRead(of: mixer, census: strips, runtime: logic.ax, permittingRead: {
                (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
            })
        }

        /// Capture only while the old complete census and its actual reciprocal
        /// selected child are current. The returned value never consults mutable
        /// association state after a redraw.
        func originalHeaderFocusBaseline(observedPairs: [Pair],
            geometry: MixerViewportGeometry? = nil) -> OriginalHeaderFocusBaseline? {
            guard expectedIndex == originalIndex, CFEqual(expectedFocus, originalFocus) else { return nil }
            if originalSelectedChild != nil || expectedSelectedChild != nil {
                guard let originalSelectedChild, let expectedSelectedChild,
                      CFEqual(originalSelectedChild, originalFocus),
                      CFEqual(expectedSelectedChild, originalFocus) else { return nil }
            }
            guard case .observed(let child) = selectedChildRead(), CFEqual(child, originalFocus) else { return nil }
            guard permitsRead() else { return nil }
            guard let currentViewport = currentViewport(),
                  Self.sameViewport(currentViewport, expectedViewport) else { return nil }
            guard observedPairs.filter({ CFEqual($0.strip.strip, originalFocus) }).count == 1,
                  let pair = observedPairs.first(where: {
                      CFEqual($0.strip.strip, originalFocus)
                          && CFEqual($0.track.header, headers[originalIndex])
                  }) else { return nil }
            guard pair.track.currentIndex(in: self) == originalIndex,
                  pair.strip.currentIndex(in: self) != nil else { return nil }
            guard let mixerGeometry = geometry ?? observedMixerViewportGeometry(),
                  !mixerGeometry.conflictingHorizontalControl else { return nil }
            return .init(app: app, pid: pid, window: window, title: title,
                document: document, rail: rail, railPath: railPath, headers: headers,
                mixer: mixer, mixerPath: path, strips: strips, focus: originalFocus,
                selectedHeader: headers[originalIndex], transport: transport,
                transportPaths: transportPaths, viewport: currentViewport,
                viewportPaths: viewportPaths, mixerGeometry: mixerGeometry)
        }

        /// Move keyboard focus once to Logic's exact current selected-child
        /// successor after the focused strip and possibly others retire in place.
        /// This is not source discovery: the ordinary retained-header observation
        /// below must still establish every current pair and inverse.
        static func reacquireRetiredOriginalHeaderFocus(
            _ baseline: OriginalHeaderFocusBaseline,
            runtime: AXLogicProElements.Runtime,
            restoringMixerGeometry geometry: MixerViewportGeometry?
        ) async -> (handoff: OriginalHeaderFocusHandoff?, effects: SessionPopulationObservation.UIEffects) {
            var effects = SessionPopulationObservation.UIEffects()
            guard AXHelpers.HelpReadGuard.current?.stopped != true else {
                Log.info("Retired original-header focus handoff refused at Help guard", subsystem: "ax")
                return (nil, effects)
            }
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  runtime.logicProPID() == baseline.pid,
                  runtime.focusedApplicationPID() == baseline.pid,
                  let app = AXLogicProElements.appRoot(runtime: runtime), CFEqual(app, baseline.app),
                  let geometry,
                  CFEqual(geometry.window, baseline.window),
                  CFEqual(geometry.mixer, baseline.mixer),
                  geometry.document.utf8.elementsEqual(baseline.document.utf8),
                  geometry.headers.count == baseline.headers.count,
                  zip(geometry.headers, baseline.headers).allSatisfy({ CFEqual($0, $1) }),
                  geometry.hasSameViewportPosition(as: baseline.mixerGeometry) else {
                Log.info("Retired original-header focus handoff refused at entry custody", subsystem: "ax")
                return (nil, effects)
            }

            func currentSelectedChild(in strips: [AXUIElement]) -> AXUIElement? {
                let read = AXHelpers.getNonHelpAttributes(baseline.mixer,
                    [kAXSelectedChildrenAttribute as String], runtime: runtime.ax,
                    permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })[0]
                guard case .success(.some(let raw)) = read,
                      CFGetTypeID(raw) == CFArrayGetTypeID() else { return nil }
                let array = unsafeDowncast(raw, to: CFArray.self)
                guard CFArrayGetCount(array) == 1 else { return nil }
                let value = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFTypeRef.self)
                guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                let child = unsafeBitCast(value, to: AXUIElement.self)
                guard strips.filter({ CFEqual($0, child) }).count == 1,
                      let parent: AXUIElement = AXHelpers.getAttribute(child,
                        kAXParentAttribute as String, runtime: runtime.ax),
                      CFEqual(parent, baseline.mixer) else { return nil }
                return child
            }

            func passiveStripMatches(_ focus: AXUIElement, strips: [AXUIElement]) -> Bool {
                guard strips.filter({ CFEqual($0, focus) }).count == 1,
                      AXHelpers.getRole(focus, runtime: runtime.ax) == kAXLayoutItemRole as String,
                      AXHelpers.isAttributeSettable(focus, kAXValueAttribute as String,
                        runtime: runtime.ax) == false else { return false }
                let attributes = [kAXValueAttribute, kAXSelectedTextAttribute,
                                  kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute] as [String]
                let readings = AXHelpers.getNonHelpAttributes(focus, attributes, runtime: runtime.ax,
                    permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
                for (attribute, reading) in zip(attributes, readings) {
                    switch reading {
                    case .failure(let error) where error.isDefinitiveAbsence: continue
                    case .success(.some(let value)):
                        guard attribute == kAXNumberOfCharactersAttribute as String
                                || attribute == kAXInsertionPointLineNumberAttribute as String,
                              CFGetTypeID(value) == CFNumberGetTypeID(),
                              let number = value as? NSNumber, number.doubleValue == 0 else { return false }
                    default: return false
                    }
                }
                return true
            }

            var scopeStage = "gate"
            func scope(
                expectedFocus: AXUIElement,
                revalidatingAfterGeometry: Bool = false
            ) -> (strips: [AXUIElement], child: AXUIElement)? {
                scopeStage = "gate"
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      runtime.logicProPID() == baseline.pid,
                      runtime.focusedApplicationPID() == baseline.pid else { return nil }
                if revalidatingAfterGeometry {
                    scopeStage = "focus"
                    guard let focus: AXUIElement = AXHelpers.getAttribute(baseline.app,
                            kAXFocusedUIElementAttribute as String, runtime: runtime.ax),
                          CFEqual(focus, expectedFocus) else { return nil }
                }
                scopeStage = "window"
                guard
                      AXHelpers.getAttribute(baseline.app, kAXFrontmostAttribute as String,
                        runtime: runtime.ax) as Bool? == true,
                      let main: AXUIElement = AXHelpers.getAttribute(baseline.app,
                        kAXMainWindowAttribute as String, runtime: runtime.ax),
                      let focusedWindow: AXUIElement = AXHelpers.getAttribute(baseline.app,
                        kAXFocusedWindowAttribute as String, runtime: runtime.ax),
                      CFEqual(main, baseline.window), CFEqual(focusedWindow, baseline.window),
                      AXHelpers.getTitle(baseline.window, runtime: runtime.ax)?
                        .utf8.elementsEqual(baseline.title.utf8) == true,
                      case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(
                        baseline.window, runtime: runtime),
                      document.utf8.elementsEqual(baseline.document.utf8),
                      !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked else { return nil }
                scopeStage = "rail"
                guard
                      let rail = AXLogicProElements.uniqueTrackHeaderRail(in: baseline.window, runtime: runtime),
                      CFEqual(rail, baseline.rail),
                      let railPath = Self.path(rail, to: baseline.window, ax: runtime.ax),
                      Self.same(railPath, baseline.railPath),
                      case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(
                        in: baseline.window, runtime: runtime),
                      Self.same(headers, baseline.headers),
                      let selected = Self.exclusiveIndex(headers, ax: runtime.ax),
                      CFEqual(headers[selected], baseline.selectedHeader) else { return nil }
                scopeStage = "mixer"
                guard
                      let mixerPath = Self.path(baseline.mixer, to: baseline.window, ax: runtime.ax),
                      Self.same(mixerPath, baseline.mixerPath),
                      AXLogicProElements.isMixerContainerRole(AXHelpers.getRole(
                        baseline.mixer, runtime: runtime.ax)) else { return nil }
                scopeStage = "census"
                guard let census = AXLogicProElements.mixerChannelStripsIfCompletelyRead(
                        in: baseline.mixer, runtime: runtime.ax),
                      census.strips.count == baseline.strips.count else { return nil }
                guard !census.strips.contains(where: { CFEqual($0, baseline.focus) }),
                      zip(baseline.strips, census.strips).allSatisfy({ old, current in
                          CFEqual(old, current) || (!census.strips.contains(where: { CFEqual($0, old) })
                              && !baseline.strips.contains(where: { CFEqual($0, current) }))
                      }) else { return nil }
                scopeStage = "selected_child"
                guard
                      let child = currentSelectedChild(in: census.strips),
                      passiveStripMatches(child, strips: census.strips),
                      !CFEqual(child, baseline.focus) else { return nil }
                scopeStage = "popup"
                guard
                      AccessibilityChannel.checkedOutputPopupMenus(
                        in: baseline.mixer, runtime: runtime.ax)?.isEmpty == true,
                      runtime.onScreenWindowList().map({
                        LogicOnScreenWindows.popupMenuCount($0, logicPID: baseline.pid) == 0
                      }) == true else { return nil }
                scopeStage = "transport"
                guard
                      Self.stoppedTransportPathsMatch(baseline.transportPaths,
                        activity: baseline.transport, window: baseline.window, logic: runtime) else { return nil }
                scopeStage = "viewport"
                guard
                      let currentViewport = Self.viewport(baseline.window, ax: runtime.ax,
                        held: baseline.viewport),
                      Self.sameViewport(currentViewport, baseline.viewport),
                      let viewportPaths = Self.viewportPaths(currentViewport,
                        window: baseline.window, ax: runtime.ax),
                      viewportPaths.count == baseline.viewportPaths.count,
                      zip(viewportPaths, baseline.viewportPaths).allSatisfy({ Self.same($0, $1) })
                else { return nil }
                if !revalidatingAfterGeometry {
                    scopeStage = "mixer_geometry"
                    guard let currentGeometry = Self.observedMixerViewportGeometry(
                            app: baseline.app, window: baseline.window, mixer: baseline.mixer,
                            path: baseline.mixerPath, headers: headers, strips: census.strips,
                            document: baseline.document, runtime: runtime),
                          let baselineRows = baseline.mixerGeometry.withRows(of: currentGeometry),
                          let targetRows = geometry.withRows(of: currentGeometry),
                          currentGeometry.hasSameViewportPosition(as: baselineRows),
                          currentGeometry.hasSameViewportPosition(as: targetRows) else { return nil }
                    scopeStage = "focus"
                    guard let focus: AXUIElement = AXHelpers.getAttribute(baseline.app,
                            kAXFocusedUIElementAttribute as String, runtime: runtime.ax),
                          CFEqual(focus, expectedFocus) else { return nil }
                }
                scopeStage = "accepted"
                return (census.strips, child)
            }

            guard let before = scope(expectedFocus: baseline.focus) else {
                Log.info("Retired original-header focus handoff refused at \(scopeStage)", subsystem: "ax")
                return (nil, effects)
            }
            guard
                  AXHelpers.isAttributeSettable(before.child, kAXFocusedAttribute as String,
                    runtime: runtime.ax) == true,
                  let deciding = scope(expectedFocus: baseline.focus),
                  CFEqual(deciding.child, before.child),
                  deciding.strips.count == before.strips.count,
                  zip(deciding.strips, before.strips).allSatisfy({ CFEqual($0, $1) }),
                  let actionBoundary = scope(expectedFocus: baseline.focus,
                    revalidatingAfterGeometry: true),
                  CFEqual(actionBoundary.child, deciding.child),
                  actionBoundary.strips.count == deciding.strips.count,
                  zip(actionBoundary.strips, deciding.strips).allSatisfy({ CFEqual($0, $1) }),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                Log.info("Retired original-header focus handoff refused at action boundary", subsystem: "ax")
                return (nil, effects)
            }
            effects.navigationPerformed = true
            effects.restoration = "not_restored"
            effects.attempted.append("mixer_focus_reacquisition")
            _ = AXHelpers.setAttribute(actionBoundary.child, kAXFocusedAttribute as String,
                NSNumber(value: true), runtime: runtime.ax)
            for attempt in 0..<3 {
                guard let current: AXUIElement = AXHelpers.getAttribute(baseline.app,
                    kAXFocusedUIElementAttribute as String, runtime: runtime.ax) else {
                    effects.reason = "mixer_focus_reacquisition_unverified"
                    return (nil, effects)
                }
                // Logic can focus the owning Mixer pane while keeping the written child selected.
                let owner = baseline.mixerPath.dropFirst()
                if CFEqual(current, actionBoundary.child) || (owner.first.map { CFEqual(current, $0) } == true
                    && Self.passiveMixerArea(Array(owner), railPath: baseline.railPath,
                        window: baseline.window, ax: runtime.ax).map { CFEqual($0, baseline.mixer) } == true) {
                    guard let final = scope(expectedFocus: current),
                          CFEqual(final.child, actionBoundary.child),
                          final.strips.count == actionBoundary.strips.count,
                          zip(final.strips, actionBoundary.strips).allSatisfy({ CFEqual($0, $1) }),
                          (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                        effects.reason = "mixer_focus_reacquisition_unverified"
                        return (nil, effects)
                    }
                    effects.changed.append("keyboard_focus_replacement")
                    effects.restoration = "restored"
                    return (.init(baseline: baseline, selectedChild: actionBoundary.child, replacementFocus: current,
                        strips: actionBoundary.strips), effects)
                }
                guard CFEqual(current, baseline.focus), attempt < 2 else {
                    effects.reason = "mixer_focus_reacquisition_unverified"
                    return (nil, effects)
                }
                do { try await Task.sleep(for: .milliseconds(25)) } catch {
                    effects.reason = "mixer_focus_reacquisition_unverified"
                    return (nil, effects)
                }
            }
            effects.reason = "mixer_focus_reacquisition_unverified"
            return (nil, effects)
        }

        private var associationStrip: AXUIElement { expectedSelectedChild ?? expectedFocus }

        private func railMetadataRetainsStripCustody() -> Bool {
            guard originalRailFocus != nil else { return true }
            markEntry("entry_rail_strip_census")
            // R965-RAIL-C001: the new rail metadata reads can retire an old
            // selected child while leaving its old parent/relationship readable.
            guard let current = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: logic.ax) else { return false }
            return Self.same(strips, current.strips)
        }

        private func selectedChildCustodyMatches() -> Bool {
            guard let expectedSelectedChild else { return true }
            markEntry("entry_selected_child")
            if stackScroll == nil {
                guard case .observed(let child) = selectedChildRead(), CFEqual(child, expectedSelectedChild),
                      Self.exclusiveIndex(headers, ax: logic.ax) == expectedIndex else { return lose() }
            }
            guard let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String,
                    runtime: logic.ax), CFEqual(focus, expectedFocus), passiveAssociationFocusMatches(focus),
                  railMetadataRetainsStripCustody() else { return lose() }
            markEntry("entry_final_window")
            // One fresh same-app window decision; retain the preceding rail
            // renewal and the following document/PID bookends independently.
            let windows = AXHelpers.getNonHelpAttributes(app,
                [kAXMainWindowAttribute, kAXFocusedWindowAttribute] as [String], runtime: logic.ax,
                permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
            guard case .success(.some(let main)) = windows[0], CFGetTypeID(main) == AXUIElementGetTypeID(),
                  case .success(.some(let focusedWindow)) = windows[1], CFGetTypeID(focusedWindow) == AXUIElementGetTypeID(),
                  CFEqual(main, window), CFEqual(focusedWindow, window), currentWindowScopeMatches(),
                  applicationIsCurrent(),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  // Window/document reads can themselves move focus. The rail's
                  // retained child is not permission for a later foreign focus.
                  let afterWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String,
                    runtime: logic.ax), CFEqual(afterWindow, expectedFocus) else {
                return lose()
            }
            return true
        }

        /// A selection capture that starts on the exact passive Track rail may
        /// need its Mixer's already-held selected child focused before the two
        /// population bookends. This is not discovery: both endpoints, the
        /// reciprocal selected-child relationship and the complete populations
        /// were retained by this association. Refuse unless the original rail
        /// focus is itself exactly restorable.
        func prepareSelectedChildFocusForPopulation(
            mouse: AXMouseHelper.Runtime?,
            canPostEvents: @escaping @Sendable () -> Bool,
            referenceIsCurrent: @Sendable () async -> Bool,
            stoppingWhen stop: @Sendable () -> Bool
        ) async -> Bool? {
            guard let originalRailFocus, CFEqual(originalRailFocus, originalFocus),
                  CFEqual(expectedFocus, originalFocus), expectedIndex == originalIndex,
                  let selected = expectedSelectedChild,
                  AXHelpers.isAttributeSettable(originalRailFocus, kAXFocusedAttribute as String,
                    runtime: logic.ax) == true,
                  AXHelpers.isAttributeSettable(selected, kAXFocusedAttribute as String,
                    runtime: logic.ax) == true,
                  passiveStripMatches(selected),
                  let selectedPath = Self.path(selected, to: window, ax: logic.ax),
                  Self.same(selectedPath, [selected] + path),
                  let beforeViewport = currentViewport(), Self.sameViewport(beforeViewport, expectedViewport)
            else { return nil }
            guard !stop(), permitsRead(), selectedChildCustodyMatches(),
                  let decidingViewport = currentViewport(), Self.sameViewport(decidingViewport, expectedViewport),
                  await referenceIsCurrent(),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }

            effects.navigationPerformed = true
            effects.restoration = "not_restored"
            effects.attempted.append("mixer_focus_acquisition")
            // AXFocused can change Logic synchronously before a cancellation is
            // visible to the following ownership read. Record the inverse duty
            // independently of whether that later read accepts the new focus.
            preparedPopulationFocusRestorationPending = true
            _ = AXHelpers.setAttribute(selected, kAXFocusedAttribute as String,
                NSNumber(value: true), runtime: logic.ax)

            func acceptSelectedFocus() async -> Bool {
                guard let afterViewport = currentViewport() else {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
                expectedFocus = selected
                expectedViewport = afterViewport
                preparedPopulationFocusIsActive = true
                if !effects.changed.contains("keyboard_focus") { effects.changed.append("keyboard_focus") }
                guard retainMixerViewportAfterOwnedAction(), permitsRead(), !stop(),
                      await referenceIsCurrent() else {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    _ = await restorePreparedPopulationFocus(
                        referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
                    return false
                }
                return true
            }
            for attempt in 0..<3 {
                // Do not turn a post-write cancellation into permanent native
                // custody loss. The interrupted inverse below still rechecks
                // every non-cancellation ownership boundary before restoring.
                guard !stop() else {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
                guard owned(), let focus: AXUIElement = AXHelpers.getAttribute(app,
                    kAXFocusedUIElementAttribute as String, runtime: logic.ax) else {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
                if CFEqual(focus, selected) {
                    return await acceptSelectedFocus()
                }
                guard CFEqual(focus, originalFocus) else {
                    lost = true
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
                guard attempt < 2 else { break }
                do { try await Task.sleep(for: .milliseconds(25)) } catch {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
            }

            // Logic 12.3 advertises AXFocused as settable on a channel strip
            // and returns success while leaving the Track rail focused. The
            // existing exact Name-plate click is the only measured native
            // transition to that already-held strip. It remains a single
            // click with two hit tests, immutable frame/name checks and this
            // association's request-local complete-census renewal.
            guard let mouse, canPostEvents(),
                  case .success(.some(let expectedName)) = AXPluginInstanceIdentity.stripNameResult(
                    selected, runtime: logic.ax),
                  !stop(), await referenceIsCurrent(), permitsRead(),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                effects.reason = "mixer_focus_acquisition_unverified"
                return false
            }
            let source = AXMixerStripBinding.Binding(window: window, mixer: mixer,
                strip: selected, document: document)
            let clicked = AccessibilityChannel.clickOriginalMixerNamePlate(
                source: source, expectedName: expectedName, expectedFocus: originalFocus,
                runtime: logic, transport: .init(mouse: mouse, canPostEvents: canPostEvents),
                sourceIsCurrent: { [self] in readOriginalMixerIndex(for: source) != nil },
                permittingClick: {
                    !stop() && (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                })
            for attempt in 0..<3 {
                guard owned(), let focus: AXUIElement = AXHelpers.getAttribute(app,
                    kAXFocusedUIElementAttribute as String, runtime: logic.ax) else {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
                if CFEqual(focus, selected) { return await acceptSelectedFocus() }
                guard CFEqual(focus, originalFocus) else {
                    lost = true
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
                guard clicked, attempt < 2 else {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
                do { try await Task.sleep(for: .milliseconds(25)) } catch {
                    effects.reason = "mixer_focus_acquisition_unverified"
                    return false
                }
            }
            effects.reason = "mixer_focus_acquisition_unverified"
            return false
        }

        /// Layout is a restoration duty, never a replacement peer identity.
        struct MixerViewportGeometry: @unchecked Sendable {
            let window: AXUIElement
            let mixer: AXUIElement
            let headers: [AXUIElement]
            let document: String
            let frames: [CGRect]
            let horizontal: MixerViewportPosition?
            let vertical: MixerViewportPosition?
            var conflictingHorizontalControl = false

            /// This place in the Mixer with the rows of `current`. A Send that comes or goes gives every strip a row more
            /// or less: all of them get another top and height at once and keep their lower edge (13.0.1, 12-29). Only
            /// the horizontal place is ours to bring back then. Strips of the same height at another top were scrolled
            /// up or down, and that is brought back as well. Nil when they differ in any other way.
            func withRows(of current: Self) -> Self? {
                guard frames.count == current.frames.count, let old = frames.first, let new = current.frames.first else { return nil }
                let down = new.minY - old.minY, taller = new.height - old.height
                guard zip(frames, current.frames).allSatisfy({ before, after in
                    after.width == before.width && after.minY - before.minY == down && after.height - before.height == taller
                }) else { return nil }
                if taller == 0 { return self }
                guard down == -taller else { return nil }
                var bar = current.horizontal
                if let before = horizontal, let after = current.horizontal {
                    guard CFEqual(before.control, after.control), CFEqual(before.owner, after.owner) else { return nil }
                    bar = after.with(value: before.value)
                }
                return .init(window: window, mixer: mixer, headers: headers, document: document,
                    frames: zip(frames, current.frames).map { CGRect(x: $0.minX, y: $1.minY, width: $0.width, height: $1.height) },
                    horizontal: bar, vertical: current.vertical, conflictingHorizontalControl: conflictingHorizontalControl)
            }

            func hasSameViewportPosition(as other: Self) -> Bool {
                !conflictingHorizontalControl && !other.conflictingHorizontalControl
                    && frames == other.frames && Self.agrees(horizontal, other.horizontal)
                    && Self.agrees(vertical, other.vertical)
            }

            /// This layout is `other` with exactly one strip inserted at `index` and nothing scrolled, `index` being the
            /// one the caller verified (the new strip itself). Frames are the evidence, because an unreadable scrollbar
            /// reads as no position at all: every strip before the insertion keeps its exact frame (at least one must,
            /// so `index` 0 is never accepted), the new strip takes the slot it displaced, and every later strip is the
            /// earlier one moved by one common horizontal offset, same size and row. Observed scroll positions must
            /// still agree. Any other shape is not restored.
            func hasSameScrollPosition(as other: Self, insertedAt index: Int) -> Bool {
                guard frames.count == other.frames.count + 1, index >= 1, index <= other.frames.count,
                      Self.agrees(horizontal, other.horizontal), Self.agrees(vertical, other.vertical) else { return false }
                for earlier in 0..<index where frames[earlier] != other.frames[earlier] { return false }
                if index == other.frames.count { return true }
                guard frames[index].origin == other.frames[index].origin else { return false }
                let shift = frames[index + 1].origin.x - other.frames[index].origin.x
                guard shift > 0 else { return false }
                for later in index..<other.frames.count {
                    let moved = frames[later + 1], before = other.frames[later]
                    guard moved.size == before.size, moved.origin.y == before.origin.y,
                          moved.origin.x - before.origin.x == shift else { return false }
                }
                return true
            }

            /// For callers that compare the strips' frames as well. When macOS shows scroll bars only while scrolling,
            /// Logic's bar can be read for about a second after each scroll and then not at all (13.0, 12-29, #2043).
            /// A bar that only one reading has is therefore no difference: the frames decide.
            static func agrees(_ lhs: MixerViewportPosition?, _ rhs: MixerViewportPosition?) -> Bool {
                lhs == nil || rhs == nil || samePosition(lhs, rhs)
            }

            /// The same place in two readings one after the other. The bar may have faded in between, which needs a second
            /// without scrolling; one that appeared says that something scrolled.
            static func heldPosition(_ before: MixerViewportPosition?, _ after: MixerViewportPosition?) -> Bool {
                after == nil || samePosition(before, after)
            }

            static func samePosition(_ lhs: MixerViewportPosition?, _ rhs: MixerViewportPosition?) -> Bool {
                switch (lhs, rhs) {
                case (.none, .none): return true
                case (.some(let lhs), .some(let rhs)):
                    return lhs.sameControlAndLayout(as: rhs) && lhs.value == rhs.value
                default: return false
                }
            }
        }

        struct MixerViewportPosition: @unchecked Sendable {
            let control: AXUIElement
            let owner: AXUIElement
            let value: Double
            let windowFrame: CGRect
            let mixerFrame: CGRect
            let ownerFrame: CGRect
            let controlFrame: CGRect

            func with(value: Double) -> Self {
                .init(control: control, owner: owner, value: value, windowFrame: windowFrame, mixerFrame: mixerFrame,
                      ownerFrame: ownerFrame, controlFrame: controlFrame)
            }

            func sameControlAndLayout(as other: Self) -> Bool {
                CFEqual(control, other.control) && CFEqual(owner, other.owner)
                    && windowFrame == other.windowFrame && mixerFrame == other.mixerFrame
                    && ownerFrame == other.ownerFrame && controlFrame == other.controlFrame
            }
        }

        private static func mixerViewportPosition(
            app: AXUIElement,
            window: AXUIElement,
            mixer: AXUIElement,
            path: [AXUIElement],
            runtime: AXLogicProElements.Runtime,
            horizontal: Bool, gutter: Bool = false, conflict: () -> Void = {}
        ) -> MixerViewportPosition? {
            // Owned geometry capture and its availability probe use this
            // non-Help sampler. Complete ownership checks bracket axis/value reads and
            // every strip frame as one decision; no observation survives a lost
            // scope. Repeating that full census inside each axis exhausted the
            // native acquisition deadline before the restored report could land.
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let hitTest = runtime.ax.elementAtPosition else { return nil }
            func frame(_ element: AXUIElement) -> CGRect? {
                guard let point = AXHelpers.getPosition(element, runtime: runtime.ax),
                      let size = AXHelpers.getSize(element, runtime: runtime.ax),
                      point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
                      size.width > 0, size.height > 0 else { return nil }
                return CGRect(origin: point, size: size)
            }
            guard let windowFrame = frame(window), let mixerFrame = frame(mixer),
                  let owner: AXUIElement = AXHelpers.getAttribute(mixer, kAXParentAttribute as String, runtime: runtime.ax),
                  path.count > 1, CFEqual(owner, path[1]),
                  AXHelpers.getRole(owner, runtime: runtime.ax) == kAXGroupRole as String,
                  let ownerFrame = frame(owner) else { return nil }
            let visible = windowFrame.intersection(mixerFrame)
            guard !visible.isNull, visible.width > (horizontal ? 0 : 17),
                  visible.height > (horizontal ? 17 : 0) else { return nil }
            // This point discovers a native object; its coordinates grant no
            // action authority. Logic omits this bar from its owner's children.
            var points = [horizontal ? CGPoint(x: visible.midX, y: visible.maxY - 7)
                : CGPoint(x: visible.maxX - 7, y: visible.midY)]
            // With "Show scroll bars: Always", as with a mouse attached, the bar has a gutter of its own beside the
            // strips (13.0.1: 17 points). Its thumb is an AXButton 3 points in, so the edge is what names the bar.
            let shown = windowFrame.intersection(ownerFrame)
            if gutter, horizontal, !shown.isNull, shown.maxY - mixerFrame.maxY >= 8 {
                points.append(CGPoint(x: visible.midX, y: mixerFrame.maxY + 2))
            }
            let barRoles = [kAXScrollBarRole as String, kAXValueIndicatorRole as String]
            guard let point = points.first(where: { point in
                guard case .success(let hit?) = hitTest(app, point) else { return false }
                return AXHelpers.getRole(hit, runtime: runtime.ax).map(barRoles.contains) == true
            }) else { return nil }
            let orientation = horizontal ? kAXHorizontalOrientationValue as String : kAXVerticalOrientationValue as String
            guard case .success(let hit?) = hitTest(app, point), let hitFrame = frame(hit), hitFrame.contains(point),
                  let hitWindow: AXUIElement = AXHelpers.getAttribute(hit, kAXWindowAttribute as String, runtime: runtime.ax),
                  CFEqual(hitWindow, window) else { return nil }
            let control: AXUIElement
            if AXHelpers.getRole(hit, runtime: runtime.ax) == kAXScrollBarRole as String { control = hit }
            else {
                guard AXHelpers.getRole(hit, runtime: runtime.ax) == kAXValueIndicatorRole as String,
                      let parent: AXUIElement = AXHelpers.getAttribute(hit, kAXParentAttribute as String, runtime: runtime.ax),
                      case .success(let children) = AXHelpers.childrenResult(parent, runtime: runtime.ax),
                      children.filter({ CFEqual($0, hit) }).count == 1 else { return nil }
                control = parent
            }
            // A native bar at this point with a different axis or owner is
            // contradictory evidence, not an absent bar for frame-only recovery.
            guard AXHelpers.getRole(control, runtime: runtime.ax) == kAXScrollBarRole as String else { return nil }
            guard AXHelpers.getAttribute(control, kAXOrientationAttribute as String, runtime: runtime.ax) as String? == orientation,
                  let parent: AXUIElement = AXHelpers.getAttribute(control, kAXParentAttribute as String, runtime: runtime.ax),
                  CFEqual(parent, owner),
                  let controlWindow: AXUIElement = AXHelpers.getAttribute(control, kAXWindowAttribute as String, runtime: runtime.ax),
                  CFEqual(controlWindow, window), let controlFrame = frame(control), controlFrame.contains(point)
            else { conflict(); return nil }
            guard case .success(.some(let raw)) = AXHelpers.getAttributeResult(control, kAXValueAttribute as String,
                    runtime: runtime.ax) as Result<AnyObject?, AXHelpers.AXStatusError>,
                  CFGetTypeID(raw) == CFNumberGetTypeID(), let value = raw as? NSNumber,
                  value.doubleValue.isFinite, (0...1).contains(value.doubleValue),
                  AXHelpers.isAttributeSettable(control, kAXValueAttribute as String, runtime: runtime.ax) == true
            else { return nil }
            guard case .success(let decidingHit?) = hitTest(app, point), CFEqual(decidingHit, hit),
                  frame(window) == windowFrame, frame(mixer) == mixerFrame, frame(owner) == ownerFrame,
                  frame(control) == controlFrame,
                  AXHelpers.getRole(control, runtime: runtime.ax) == kAXScrollBarRole as String,
                  AXHelpers.getAttribute(control, kAXOrientationAttribute as String, runtime: runtime.ax) as String? == orientation,
                  let decidingParent: AXUIElement = AXHelpers.getAttribute(control, kAXParentAttribute as String, runtime: runtime.ax),
                  CFEqual(decidingParent, owner),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { conflict(); return nil }
            return .init(control: control, owner: owner, value: value.doubleValue,
                windowFrame: windowFrame, mixerFrame: mixerFrame, ownerFrame: ownerFrame, controlFrame: controlFrame)
        }

        private static func observedMixerViewportGeometry(
            app: AXUIElement,
            window: AXUIElement,
            mixer: AXUIElement,
            path: [AXUIElement],
            headers: [AXUIElement],
            strips: [AXUIElement],
            document: String,
            runtime: AXLogicProElements.Runtime, gutter: Bool = false
        ) -> MixerViewportGeometry? {
            var conflictingHorizontal = false
            let horizontalBefore = mixerViewportPosition(app: app, window: window,
                mixer: mixer, path: path, runtime: runtime, horizontal: true, gutter: gutter, conflict: { conflictingHorizontal = true })
            let verticalBefore = mixerViewportPosition(app: app, window: window,
                mixer: mixer, path: path, runtime: runtime, horizontal: false)
            var frames: [CGRect] = []
            for strip in strips {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      let point = AXHelpers.getPosition(strip, runtime: runtime.ax),
                      let size = AXHelpers.getSize(strip, runtime: runtime.ax),
                      point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
                      size.width > 0, size.height > 0 else { return nil }
                frames.append(CGRect(origin: point, size: size))
            }
            let horizontalAfter = mixerViewportPosition(app: app, window: window,
                mixer: mixer, path: path, runtime: runtime, horizontal: true, gutter: gutter, conflict: { conflictingHorizontal = true })
            let verticalAfter = mixerViewportPosition(app: app, window: window,
                mixer: mixer, path: path, runtime: runtime, horizontal: false)
            guard MixerViewportGeometry.heldPosition(horizontalBefore, horizontalAfter),
                  MixerViewportGeometry.heldPosition(verticalBefore, verticalAfter),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
            return .init(window: window, mixer: mixer, headers: headers, document: document,
                frames: frames, horizontal: horizontalAfter, vertical: verticalAfter,
                conflictingHorizontalControl: conflictingHorizontal)
        }

        private func mixerViewportPosition(horizontal: Bool) -> MixerViewportPosition? {
            guard !lost else { return nil }
            return Self.mixerViewportPosition(app: app, window: window, mixer: mixer,
                path: path, runtime: logic, horizontal: horizontal, gutter: usesGutterBar)
        }

        /// Where a wide Mixer stands before every strip of it is brought into view, with the bar that does it.
        func wholeMixerGeometry() -> MixerViewportGeometry? {
            usesGutterBar = true
            return observedMixerViewportGeometry()
        }

        func observedMixerViewportGeometry() -> MixerViewportGeometry? {
            guard permitsRead(), let geometry = Self.observedMixerViewportGeometry(
                app: app, window: window, mixer: mixer, path: path, headers: headers,
                strips: strips, document: document, runtime: logic, gutter: usesGutterBar), permitsRead() else { return nil }
            return geometry
        }

        private func mixerViewportIsExpected() -> Bool {
            guard let expectedMixerViewport else { return true }
            guard let current = observedMixerViewportGeometry(),
                  current.hasSameViewportPosition(as: expectedMixerViewport) else {
                lost = true
                return false
            }
            return true
        }

        private func retainMixerViewportAfterOwnedAction() -> Bool {
            guard expectedMixerViewport != nil else { return true }
            guard let current = observedMixerViewportGeometry() else { return lose() }
            expectedMixerViewport = current
            return true
        }

        private func retainMixerViewportAfterOwnedRestore(of control: AXUIElement, value: Double) -> Bool {
            guard let expected = expectedMixerViewport else { return true }
            guard let current = observedMixerViewportGeometry() else { return lose() }
            let horizontal = expected.horizontal.map { CFEqual($0.control, control) } ?? false
            let vertical = expected.vertical.map { CFEqual($0.control, control) } ?? false
            func positionMatches(_ before: MixerViewportPosition?, _ after: MixerViewportPosition?) -> Bool {
                guard let before, let after else {
                    // The bar that was just set has to be read; of the other one the frames below decide.
                    return before.map { !CFEqual($0.control, control) } ?? true
                }
                if CFEqual(before.control, control) {
                    return before.sameControlAndLayout(as: after) && after.value == value
                }
                return MixerViewportGeometry.samePosition(before, after)
            }
            guard positionMatches(expected.horizontal, current.horizontal),
                  positionMatches(expected.vertical, current.vertical),
                  let before = expected.frames.first, let after = current.frames.first else {
                return lose()
            }
            let dx = after.minX - before.minX, dy = after.minY - before.minY
            guard dx.isFinite, dy.isFinite, (horizontal || dx == 0), (vertical || dy == 0),
                  zip(expected.frames, current.frames).allSatisfy({ old, new in
                      old.size == new.size && new.minX - old.minX == dx && new.minY - old.minY == dy
                  }) else { return lose() }
            // An exposed control can also be found by the native sampler. Only
            // this verified ordinary inverse may advance its native receipt;
            // the other axis and all unrelated positions remain unchanged.
            expectedMixerViewport = current
            return true
        }

        /// Where the Mixer's strips stand, in order. Selecting a strip that is partly outside the Mixer makes Logic
        /// scroll it into view, also when no scroll bar can be read. A redrawn strip keeps its place in this list.
        struct MixerLayout: Equatable, Sendable {
            let window: CGRect
            let mixer: CGRect
            let strips: [CGRect]

            /// The one horizontal distance every strip moved by, 0 when nothing moved, nil for any other change.
            func horizontalMove(to now: Self) -> CGFloat? {
                guard window == now.window, mixer == now.mixer else { return nil }
                return Self.horizontalMove(strips, now.strips)
            }

            static func horizontalMove(_ strips: [CGRect], _ current: [CGRect]) -> CGFloat? {
                guard strips.count == current.count,
                      let first = strips.first, let moved = current.first else { return nil }
                let shift = moved.minX - first.minX
                return zip(strips, current).allSatisfy {
                    $0.size == $1.size && $0.minY == $1.minY && $1.minX - $0.minX == shift
                } ? shift : nil
            }
        }

        func mixerLayout() -> MixerLayout? {
            func frame(_ element: AXUIElement) -> CGRect? {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
                return AXLogicProElements.elementFrame(element, runtime: logic.ax)
            }
            guard let windowFrame = frame(window), let mixerFrame = frame(mixer),
                  case .success(let children) = AXHelpers.childrenResult(mixer, runtime: logic.ax) else { return nil }
            var frames: [CGRect] = []
            for child in children where AXHelpers.getRole(child, runtime: logic.ax) == kAXLayoutItemRole as String {
                guard let rect = frame(child) else { return nil }
                frames.append(rect)
            }
            return frames.isEmpty ? nil : .init(window: windowFrame, mixer: mixerFrame, strips: frames)
        }

        /// The last check of an inspection: the Mixer stands where it stood, or the effects say where it went.
        /// Only the left end can be put back without a scroll bar, by Scroll To > Audio when an audio strip is first.
        /// False when a restored inspection turns out to have changed the Mixer in another way, or could not be read.
        func settleMixerScroll(from before: MixerLayout, firstStripIsAudio: Bool,
                               effects reported: inout SessionPopulationObservation.UIEffects,
                               referenceIsCurrent: @Sendable () async -> Bool,
                               stoppingWhen stop: @Sendable () -> Bool) async -> Bool {
            let wasRestored = reported.restoration == "restored"
            // A strip can still be moving, or be between two elements. Report only a layout read twice.
            func settledLayout() async -> MixerLayout? {
                var last = mixerLayout()
                if last == before { return last }
                for _ in 0..<8 {
                    do { try await Task.sleep(for: .milliseconds(40)) } catch { return nil }
                    let next = mixerLayout()
                    if next != nil, next == last { return next }
                    last = next
                }
                return nil
            }
            var now = await settledLayout()
            var menuUnsettled = false
            if let move = now.flatMap(before.horizontalMove), move != 0, wasRestored, firstStripIsAudio,
               before.strips.first?.minX == before.mixer.minX {
                let attempted = effects.attempted.count, changed = effects.changed.count
                let restored = await recoverMixerReadability(
                    restoring: .init(window: window, mixer: mixer, headers: headers, document: document,
                        frames: before.strips, horizontal: nil, vertical: nil),
                    onlyLeaf: "audio", referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
                reported.attempted += effects.attempted.dropFirst(attempted)
                reported.changed += effects.changed.dropFirst(changed)
                menuUnsettled = !restored && effects.attempted.count > attempted && !scrollLandedElsewhere
                now = await settledLayout()
            }
            guard !menuUnsettled, let now, let move = before.horizontalMove(to: now) else {
                reported.restoration = "not_restored"
                reported.reason = reported.reason ?? "association_mixer_viewport_restoration_unverified"
                return !wasRestored
            }
            guard move != 0, let old = before.strips.first, let new = now.strips.first else { return true }
            if !reported.changed.contains("mixer_horizontal_viewport") { reported.changed.append("mixer_horizontal_viewport") }
            reported.mixerOriginBefore = [Double(old.minX), Double(old.minY)]
            reported.mixerOriginAfter = [Double(new.minX), Double(new.minY)]
            if wasRestored { reported.restoration = "partially_restored" }
            return true
        }

        /// The installed Scroll To menu exposes existing physical rows without
        /// selecting a channel, synthesizing keys or changing a routing value.
        /// Only route readers that independently verify every peer may accept horizontal drift.
        /// `drawingAll`: a strip that Logic made new has no insert names before it was once in
        /// view (LB-204). The Mixer then has to visit both ends before it returns.
        func recoverMixerReadability(
            restoring original: MixerViewportGeometry,
            onlyLeaf: String? = nil,
            drawingAll: Bool = false,
            allowHorizontalMove: Bool = false,
            unreadRoutes: () -> [Int] = { [] },
            readShown: () async -> Void = {},
            referenceIsCurrent: @Sendable () async -> Bool,
            stoppingWhen stop: @Sendable () -> Bool
        ) async -> Bool {
            let originalStrips = strips
            var recoveryStage = "original_geometry", recovered = false
            scrollLandedElsewhere = false
            // With one leaf no scroll bar was read before, and one can appear while the Mixer scrolls.
            // The strips' frames then decide alone.
            func landed(_ geometry: MixerViewportGeometry) -> Bool {
                onlyLeaf == nil ? geometry.hasSameViewportPosition(as: original) : geometry.frames == original.frames
            }
            defer {
                if !recovered { Log.info("Owned Mixer Scroll To recovery refused at \(recoveryStage)", subsystem: "ax") }
            }
            guard !original.conflictingHorizontalControl, CFEqual(original.window, window), CFEqual(original.mixer, mixer),
                  original.document.utf8.elementsEqual(document.utf8),
                  Self.same(original.headers, headers), original.frames.count == strips.count,
                  !stop(), await referenceIsCurrent(), permitsRead() else { return false }
            recoveryStage = "owned_view_discovery"
            guard let parent: AXUIElement = AXHelpers.getAttribute(mixer, kAXParentAttribute as String, runtime: logic.ax),
                  let parentPath = Self.path(parent, to: window, ax: logic.ax),
                  case .success(let buttons) = AXHelpers.censusDescendantResult(of: parent,
                    role: kAXMenuButtonRole as String, maxDepth: 32, runtime: logic.ax,
                    requiresCompleteTraversal: true,
                    permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
            else { return false }
            var views: [AXUIElement] = []
            for button in buttons.matches {
                switch AXLocalePolicy.elementMatchesResult(button, AXLocalePolicy.viewMenuBar, runtime: logic.ax) {
                case .success(true): views.append(button)
                case .success(false): break
                case .failure: return false
                }
            }
            guard views.count == 1, let view = views.first,
                  let viewPath = Self.path(view, to: window, ax: logic.ax),
                  viewPath.contains(where: { CFEqual($0, parent) }), permitsRead() else { return false }
            func scopeHeld() -> Bool {
                guard !stop(), permitsRead(),
                      let currentParent: AXUIElement = AXHelpers.getAttribute(mixer, kAXParentAttribute as String, runtime: logic.ax),
                      CFEqual(currentParent, parent),
                      let currentParentPath = Self.path(parent, to: window, ax: logic.ax),
                      Self.same(currentParentPath, parentPath),
                      let currentViewPath = Self.path(view, to: window, ax: logic.ax),
                      Self.same(currentViewPath, viewPath) else { return false }
                // Path reads can themselves coincide with scope loss. Renew
                // native custody after those deciding reads, not before them.
                return permitsRead()
            }
            func childMenus(_ owner: AXUIElement) -> [AXUIElement]? {
                guard case .success(let children) = AXHelpers.childrenResult(owner, runtime: logic.ax) else {
                    Log.info("Owned Mixer menu children unreadable", subsystem: "ax"); return nil
                }
                var menus: [AXUIElement] = []
                for child in children {
                    guard let role = AXHelpers.getRole(child, runtime: logic.ax) else {
                        Log.info("Owned Mixer menu child role unreadable", subsystem: "ax"); return nil
                    }
                    if role == kAXMenuRole as String {
                        let parentRead: Result<AXUIElement?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                            child, kAXParentAttribute as String, runtime: logic.ax)
                        // Logic's Mixer View root is exposed in View's children,
                        // but its native parent is the exact original controls
                        // group two edges above View. Only this measured root
                        // shape qualifies; submenus retain their direct parent.
                        let retainedViewContainer: Bool
                        if case .success(.some(let reciprocal)) = parentRead,
                           CFEqual(owner, view), viewPath.count > 3,
                           CFEqual(reciprocal, viewPath[2]),
                           AXHelpers.getRole(reciprocal, runtime: logic.ax) == kAXGroupRole as String {
                            retainedViewContainer = true
                        } else { retainedViewContainer = false }
                        guard case .success(.some(let reciprocal)) = parentRead,
                              CFEqual(reciprocal, owner) || retainedViewContainer else {
                            switch parentRead {
                            case .success(.some(let actual)):
                                Log.info("Owned Mixer menu parent differs: role=\(AXHelpers.getRole(actual, runtime: logic.ax) ?? "unread"), original_app=\(CFEqual(actual, app)), mixer_parent=\(CFEqual(actual, parent)), view_ancestor_depth=\(viewPath.firstIndex(where: { CFEqual($0, actual) }) ?? -1)", subsystem: "ax")
                            case .success(.none): Log.info("Owned Mixer menu parent absent", subsystem: "ax")
                            case .failure(let error): Log.info("Owned Mixer menu parent failed AX:\(error.raw)", subsystem: "ax")
                            }
                            return nil
                        }
                        menus.append(child)
                    }
                }
                return menus
            }
            let timing = AccessibilityChannel.OutputAssignmentTiming.live
            func uniqueItem(in menu: AXUIElement, matching labels: AXLocalePolicy.LabelSet) -> AXUIElement? {
                guard case .success(let children) = AXHelpers.childrenResult(menu, runtime: logic.ax) else { return nil }
                var matches: [AXUIElement] = []
                for child in children {
                    guard AXHelpers.getRole(child, runtime: logic.ax) == kAXMenuItemRole as String,
                          let owner: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute as String, runtime: logic.ax),
                          CFEqual(owner, menu) else { return nil }
                    switch AXLocalePolicy.elementMatchesResult(child, labels, runtime: logic.ax) {
                    case .success(true): matches.append(child)
                    case .success(false): break
                    case .failure: return nil
                    }
                }
                return matches.count == 1 ? matches.first : nil
            }
            func cancelOwnedRoot(_ root: AXUIElement) async {
                guard scopeHeld(), let roots = childMenus(view), roots.count == 1,
                      roots.first.map({ CFEqual($0, root) }) == true,
                      logic.ax.actionNames(root).contains(kAXCancelAction as String), scopeHeld(),
                      await referenceIsCurrent(), !stop(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return }
                _ = AXHelpers.performAction(root, kAXCancelAction as String, runtime: logic.ax)
                if childMenus(view)?.isEmpty == true, scopeHeld(),
                   let final = observedMixerViewportGeometry(), final.frames == original.frames,
                   let current = currentViewport(), Self.sameViewport(current, viewport),
                   await referenceIsCurrent() { effects.restoration = "restored" }
            }
            let displaced = original.horizontal == nil
                && observedMixerViewportGeometry().map({ !$0.hasSameViewportPosition(as: original) }) == true
            let clippedStart = original.frames.first.flatMap { first in
                AXHelpers.getPosition(mixer, runtime: logic.ax).map { first.minX < $0.x }
            } == true
            var firstEnd: MixerViewportGeometry?
            let ends = Self.scrollEnds(drawingAll: drawingAll, clippedStart: clippedStart)
            // LB-235: the Master can stand beyond the Outputs bank. Keep the
            // original two endpoints for the way-back calculation.
            var visits = ends
            if onlyLeaf == nil, drawingAll, unreadRoutes().contains(original.frames.count - 1) {
                visits.insert("master", at: 1)
            }
            func visitMiddle() async -> Bool {
                // Visit only unresolved intermediate banks, before the final
                // menu action restores the end. Never set a faded or replaced bar.
                guard !unreadRoutes().isEmpty,
                      let start = observedMixerViewportGeometry(), let bar = start.horizontal,
                      !start.conflictingHorizontalControl else { return true }
                let stops = Self.middleStops(frames: start.frames, width: bar.mixerFrame.width, missing: unreadRoutes())
                for value in stops where !unreadRoutes().isEmpty {
                    guard await referenceIsCurrent(), scopeHeld(), childMenus(view)?.isEmpty == true,
                          let live = observedMixerViewportGeometry(), !live.conflictingHorizontalControl,
                          let current = live.horizontal, bar.sameControlAndLayout(as: current),
                          MixerLayout.horizontalMove(start.frames, live.frames) != nil,
                          !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { break }
                    effects.attempted.append("mixer_horizontal_viewport")
                    guard AXHelpers.setAttribute(current.control, kAXValueAttribute as String,
                              NSNumber(value: value), runtime: logic.ax) else { break }
                    effects.changed.append("mixer_horizontal_viewport")
                    guard scopeHeld(), let moved = observedMixerViewportGeometry(),
                          !moved.conflictingHorizontalControl,
                          MixerLayout.horizontalMove(start.frames, moved.frames) != nil else { return false }
                    await readShown()
                }
                return true
            }
            for name in visits where onlyLeaf == nil || onlyLeaf == name {
                if onlyLeaf == nil, name == ends.last, !(await visitMiddle()) { return false }
                if name == "master", !unreadRoutes().contains(original.frames.count - 1) { continue }
                let labels = name == "master" ? AXLocalePolicy.mixerTypeFilterMasterVCA
                    : (name == "output" ? AXLocalePolicy.mixerScrollToOutputsMenuItem : AXLocalePolicy.mixerTypeFilterAudio)
                recoveryStage = name + "_view_action"
                guard childMenus(view)?.isEmpty == true,
                      AXHelpers.getAttribute(view, kAXEnabledAttribute as String, runtime: logic.ax) as Bool? == true,
                      logic.ax.actionNames(view).contains(kAXPressAction as String), scopeHeld(),
                      await referenceIsCurrent(), !stop(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                effects.navigationPerformed = true; effects.restoration = "not_restored"
                effects.attempted.append("mixer_scroll_to_" + name)
                let opened = AXHelpers.performAction(view, kAXPressAction as String, runtime: logic.ax)
                recoveryStage = name + "_owned_root"
                var roots: [AXUIElement]?
                let openDeadline = ContinuousClock.now.advanced(by: .milliseconds(timing.popupOpenTimeoutMs))
                repeat {
                    let last = ContinuousClock.now >= openDeadline
                    guard scopeHeld() else { recoveryStage = name + "_root_scope"; return false }
                    roots = childMenus(view)
                    if roots?.count == 1 { break }
                    guard roots?.isEmpty == true else { recoveryStage = name + "_root_ownership"; return false }
                    guard !last, !AXHelpers.controlLookupStopped else { recoveryStage = name + "_root_timeout"; return false }
                    if ContinuousClock.now >= openDeadline { continue }
                    do { try await Task.sleep(for: .milliseconds(timing.pollIntervalMs)) } catch { return false }
                } while true
                guard let roots, roots.count == 1, let root = roots.first else { return false }
                // A failed AX acknowledgement does not prove no effect. Only
                // this original View's uniquely owned reciprocal root may close.
                guard opened else { await cancelOwnedRoot(root); return false }
                recoveryStage = name + "_scoped_leaf"
                guard let scrollTo = uniqueItem(in: root, matching: AXLocalePolicy.mixerScrollToMenuItem),
                      let submenus = childMenus(scrollTo), submenus.count == 1, let submenu = submenus.first,
                      !stop() else { await cancelOwnedRoot(root); return false }
                guard let leaf = uniqueItem(in: submenu, matching: labels),
                      AXHelpers.getAttribute(leaf, kAXEnabledAttribute as String, runtime: logic.ax) as Bool? == true,
                      logic.ax.actionNames(leaf).contains(kAXPressAction as String),
                      let currentRoots = childMenus(view), currentRoots.count == 1,
                      currentRoots.first.map({ CFEqual($0, root) }) == true,
                      scopeHeld(),
                      await referenceIsCurrent(), !stop(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                    await cancelOwnedRoot(root)
                    if name == "master", childMenus(view)?.isEmpty == true, scopeHeld() { continue }
                    return false
                }
                guard AXHelpers.performAction(leaf, kAXPressAction as String, runtime: logic.ax) else {
                    await cancelOwnedRoot(root); return false
                }
                recoveryStage = name + "_closed_root"
                let closeDeadline = ContinuousClock.now.advanced(by: .milliseconds(timing.popupCloseTimeoutMs))
                repeat {
                    let last = ContinuousClock.now >= closeDeadline
                    guard scopeHeld() else { return false }
                    if childMenus(view)?.isEmpty == true { break }
                    guard !last, !AXHelpers.controlLookupStopped else { await cancelOwnedRoot(root); return false }
                    if ContinuousClock.now >= closeDeadline { continue }
                    do { try await Task.sleep(for: .milliseconds(timing.pollIntervalMs)) } catch { return false }
                } while true
                guard childMenus(view)?.isEmpty == true, scopeHeld() else { return false }
                effects.changed.append("mixer_scroll_to_" + name)
                // A wide All view may have started at Outputs with no exposed
                // scrollbar. Audio would undo this exact return to the saved bank.
                if onlyLeaf != nil || (name == "output" && original.horizontal == nil && (displaced || clippedStart)
                    && (!drawingAll || name == ends.last)) {
                    // Menu dismissal can precede the strip redraw. Do not issue
                    // another scroll until the saved geometry has had time to land.
                    let end = ContinuousClock.now.advanced(by: .milliseconds(250))
                    var returned = false
                    repeat {
                        guard !stop(), scopeHeld(), await referenceIsCurrent() else { return false }
                        let observed = observedMixerViewportGeometry()
                        // Keep an earlier value only while the last census still proves that exact bank.
                        if name == ends.first {
                            let faded = firstEnd.map { prior in
                                observed?.horizontal == nil && prior.horizontal != nil
                                    && observed?.hasSameViewportPosition(as: prior) == true
                            } ?? false
                            if !faded { firstEnd = observed }
                        }
                        if observed.map(landed) == true {
                            returned = true
                            break
                        }
                        if ContinuousClock.now >= end { break }
                        do { try await Task.sleep(for: .milliseconds(timing.pollIntervalMs)) } catch { return false }
                    } while true
                    if returned { await readShown(); break }
                } else if onlyLeaf == nil, original.horizontal == nil, name == ends.first {
                    firstEnd = observedMixerViewportGeometry()
                }
                await readShown()
            }
            recoveryStage = "final_geometry_read"
            guard var final = observedMixerViewportGeometry() else { return false }
            // A fading bar gives us no saved value. Interpolate only within two owned
            // scrolls of the same row, in either menu order. Outputs need not be 1.
            func inferredHorizontal() -> MixerViewportPosition? {
                guard onlyLeaf == nil, original.horizontal == nil, let firstEnd,
                      !firstEnd.conflictingHorizontalControl, !final.conflictingHorizontalControl,
                      let b = final.horizontal,
                      let x = original.frames.first?.minX, let start = firstEnd.frames.first?.minX,
                      let finish = final.frames.first?.minX, start != finish, x != finish,
                      (min(start, finish)...max(start, finish)).contains(x),
                      zip(firstEnd.frames, original.frames).allSatisfy({ sample, saved in
                          sample.size == saved.size && sample.minY == saved.minY && sample.minX - saved.minX == start - x
                      }) else { return nil }
                guard let a = firstEnd.horizontal else {
                    // Outputs may stop short of 1. This span is only a first estimate.
                    // When Audio was first and its bar faded, use the fraction of
                    // the observed Outputs value. Verify the estimate on the row.
                    let estimate = finish > start
                        ? b.value + Double((finish - x) / (finish - start))
                        : b.value * Double((start - x) / (start - finish))
                    guard (0...1).contains(estimate) else { return nil }
                    return b.with(value: estimate)
                }
                guard a.sameControlAndLayout(as: b), a.value == 0 || b.value == 0,
                      a.value != b.value, (start < finish) == (a.value > b.value) else { return nil }
                let (zero, other, scale) = a.value == 0 ? (start, finish, b.value) : (finish, start, a.value)
                let value = scale * Double((zero - x) / (zero - other))
                guard (0...1).contains(value) else { return nil }
                return b.with(value: value)
            }
            let wayBack = inferredHorizontal()
            if onlyLeaf == nil, original.horizontal == nil, wayBack == nil, !landed(final) {
                let ends = [firstEnd, final].map { end in
                    "x=\(end?.frames.first?.minX.description ?? "unread") bar=\(end?.horizontal?.value.description ?? "unread")"
                }
                Log.info("Owned Mixer way back unknown: \(ends.joined(separator: ", "))", subsystem: "ax")
            }
            // Scroll To may also reset the omitted native vertical bar.
            // Restore Y first so an owned two-axis displacement can then restore X.
            enum Step { case vertical, horizontal, correction }
            var correction: MixerViewportPosition?
            for step in [Step.vertical, .horizontal, .correction] {
                let horizontal = step != .vertical
                let beforePosition: MixerViewportPosition?
                switch step {
                case .vertical: beforePosition = original.vertical
                case .horizontal: beforePosition = original.horizontal ?? wayBack
                case .correction: beforePosition = correction
                }
                let afterPosition = horizontal ? final.horizontal : final.vertical
                guard let before = beforePosition, let after = afterPosition,
                      before.value != after.value else { continue }
                recoveryStage = horizontal ? "horizontal_viewport_inverse" : "vertical_viewport_inverse"
                guard before.sameControlAndLayout(as: after),
                      let first = original.frames.first, let currentFirst = final.frames.first else { return false }
                let deltaX = currentFirst.minX - first.minX, deltaY = currentFirst.minY - first.minY
                if !horizontal, deltaX != 0 {
                    guard let originalHorizontal = original.horizontal, let currentHorizontal = final.horizontal,
                          originalHorizontal.sameControlAndLayout(as: currentHorizontal),
                          originalHorizontal.value != currentHorizontal.value else { return false }
                }
                guard deltaX.isFinite, deltaY.isFinite, (!horizontal || deltaY == 0),
                      zip(original.frames, final.frames).allSatisfy({ a, b in
                    a.size == b.size && b.minX - a.minX == deltaX && b.minY - a.minY == deltaY
                }), await referenceIsCurrent(),
                      let deciding = observedMixerViewportGeometry(), deciding.hasSameViewportPosition(as: final)
                else { return false }
                // Never write a faded control. Route readers can still verify a stable row below.
                if horizontal, allowHorizontalMove, deciding.horizontal == nil {
                    final = deciding
                    break
                }
                guard let live = horizontal ? deciding.horizontal : deciding.vertical,
                      MixerViewportGeometry.samePosition(live, after),
                      childMenus(view)?.isEmpty == true, scopeHeld(),
                      !stop(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                let effect = horizontal ? "mixer_horizontal_viewport" : "mixer_vertical_viewport"
                effects.attempted.append(effect)
                let accepted = AXHelpers.setAttribute(live.control, kAXValueAttribute as String,
                    NSNumber(value: before.value), runtime: logic.ax)
                guard let restored = observedMixerViewportGeometry(), accepted else { return false }
                if horizontal, allowHorizontalMove, restored.horizontal == nil {
                    guard !restored.conflictingHorizontalControl, scopeHeld(),
                          childMenus(view)?.isEmpty == true else { return false }
                    final = restored
                    break
                }
                guard let position = horizontal ? restored.horizontal : restored.vertical,
                      position.sameControlAndLayout(as: before),
                      // AX can store the interpolated Double as a Float. Strip coordinates remain exact.
                      (horizontal && original.horizontal == nil
                          ? Float(position.value) == Float(before.value) : position.value == before.value),
                      MixerViewportGeometry.agrees(horizontal ? restored.vertical : restored.horizontal,
                          horizontal ? final.vertical : final.horizontal),
                      !restored.conflictingHorizontalControl, let moved = restored.frames.first,
                      scopeHeld() else { return false }
                let residual = moved.minX - first.minX
                let estimating = step == .horizontal && original.horizontal == nil && firstEnd?.horizontal == nil
                guard zip(zip(original.frames, final.frames), restored.frames).allSatisfy({ prior, current in
                    let (baseline, previous) = prior
                    return current.size == previous.size && (horizontal
                        ? current.minX - baseline.minX == (estimating || allowHorizontalMove ? residual : 0) && current.minY == previous.minY
                        : current.minY == baseline.minY && current.minX == previous.minX)
                }) else { return false }
                if estimating, residual != 0 {
                    let travel = currentFirst.minX - moved.minX
                    guard travel != 0, (travel > 0) == (position.value > after.value) else { return false }
                    let value = after.value + (position.value - after.value) * Double(deltaX / travel)
                    guard (0...1).contains(value), Float(value) != Float(position.value) else { return false }
                    correction = position.with(value: value)
                }
                effects.changed.append(effect)
                final = restored
            }
            recoveryStage = "final_strip_frames"
            let shifted = !landed(final)
            if shifted {
                guard !final.conflictingHorizontalControl,
                      MixerViewportGeometry.agrees(original.vertical, final.vertical),
                      let move = MixerLayout.horizontalMove(original.frames, final.frames), move != 0, move.isFinite,
                      let settled = observedMixerViewportGeometry(), settled.hasSameViewportPosition(as: final),
                      childMenus(view)?.isEmpty == true, scopeHeld() else { return false }
            }
            recoveryStage = "final_viewport_read"
            guard let current = currentViewport() else { return false }
            recoveryStage = "final_expected_viewport"
            guard Self.sameViewport(current, expectedViewport) else { return false }
            recoveryStage = "final_original_viewport"
            guard Self.sameViewport(current, viewport) else { return false }
            recoveryStage = "final_reference"
            guard await referenceIsCurrent() else { return false }
            recoveryStage = "final_native_custody"
            guard !stop(), permitsRead(), !stop() else { return false }
            if shifted {
                guard Self.same(originalStrips, strips), let old = original.frames.first,
                      let new = final.frames.first else { return false }
                scrollLandedElsewhere = true
                guard allowHorizontalMove else { return false }
                effects.changed.append("mixer_horizontal_viewport")
                effects.mixerOriginBefore = [Double(old.minX), Double(old.minY)]
                effects.mixerOriginAfter = [Double(new.minX), Double(new.minY)]
                effects.restoration = "partially_restored"
            } else {
                effects.restoration = "restored"
            }
            recovered = true
            return true
        }

        static func middleStops(frames: [CGRect], width: CGFloat, missing: [Int]) -> [Double] {
            guard let first = frames.first, let last = frames.last, width > first.width else { return [] }
            let travel = last.maxX - first.minX - width
            guard travel > width else { return [] }
            var stops: [Double] = []
            var edge = first.minX + width
            for i in missing.sorted() where frames.indices.contains(i) {
                let frame = frames[i]
                guard frame.maxX > edge, frame.minX < last.maxX - width else { continue }
                let offset = frame.minX - first.minX
                guard offset > 0, offset < travel else { continue }
                stops.append(Double(offset / travel))
                edge = frame.minX + width
            }
            return stops
        }

        /// Outputs, then Audio. A Mixer that already stands at Outputs does not move for the first
        /// one, so to draw its other end it goes to Audio and then comes back.
        static func scrollEnds(drawingAll: Bool, clippedStart: Bool) -> [String] {
            drawingAll && clippedStart ? ["audio", "output"] : ["output", "audio"]
        }

        var hasPassiveMixerGroup: Bool { mixerGroupPath != nil }

        // Both reads independently passed their full stability checks. Report
        // the fresh values after restoration, but never transfer proofs across
        // a different document, ordered population, name or selection.
        func restoredIdentityDifference(_ before: SessionPopulationObservation.FreshPopulation,
                                        _ after: SessionPopulationObservation.FreshPopulation) -> String? {
            guard before.stable, after.stable else { return "unstable_read" }
            guard let a = before.project, let b = after.project,
                  a.name.utf8.elementsEqual(b.name.utf8), a.filePath == b.filePath else { return "project" }
            guard before.fileTrackCount == after.fileTrackCount else { return "file_track_count" }
            guard before.hiddenTracksShown == after.hiddenTracksShown else { return "hidden_view" }
            guard before.mixerPresentation == after.mixerPresentation else { return "mixer_presentation" }
            guard let old = before.tracks, let new = after.tracks,
                  old.count == headers.count, new.count == headers.count else { return "track_count" }
            for i in headers.indices {
                let x = old[i], y = new[i]
                guard x.id == y.id, let lhs = x.physicalBinding, let rhs = y.physicalBinding,
                      CFEqual(lhs.header, headers[i]), CFEqual(lhs.window, window),
                      lhs.document.utf8.elementsEqual(document.utf8), lhs.matches(rhs) else { return "track_owner[\(i)]" }
                guard x.name.utf8.elementsEqual(y.name.utf8) else { return "track_name[\(i)]" }
                guard x.isStackHeader == y.isStackHeader, x.stackCollapsed == y.stackCollapsed else { return "stack[\(i)]" }
                guard x.selectionReadback == y.selectionReadback, x.isSelected == y.isSelected else { return "selection[\(i)]" }
                guard x.hideButtonReadback == y.hideButtonReadback else { return "hide[\(i)]" }
            }
            guard let previous = before.strips, let current = after.strips,
                  previous.count == strips.count, current.count == strips.count else { return "strip_count" }
            for i in strips.indices {
                guard let lhs = previous[i].physicalBinding, let rhs = current[i].physicalBinding,
                      lhs.matches(rhs), CFEqual(lhs.strip, strips[i]), CFEqual(lhs.mixer, mixer),
                      CFEqual(lhs.window, window), lhs.document.utf8.elementsEqual(document.utf8)
                else { return "strip_owner[\(i)]" }
                guard previous[i].name.map({ Array($0.utf8) }) == current[i].name.map({ Array($0.utf8) })
                else { return "strip_name[\(i)]" }
            }
            return nil
        }

        // Nomination only. The retained header and selected child must still agree.
        static func allViewCandidate(index: Int, tracks: [String], strips: [String?],
                                     input: (Int) -> InputSlotObservation?) -> Int? {
            guard tracks.indices.contains(index), !tracks[index].isEmpty,
                  tracks.filter({ $0 == tracks[index] }).count == 1 else { return nil }
            let matches = strips.indices.filter { strips[$0] == tracks[index] }
            if matches.count <= 1 { return matches.first }
            // A sole instrument without an input slot can share its name with returns.
            var instrument: Int?
            for i in matches {
                guard let slot = input(i) else { return nil }
                if slot.state == .noSlot, instrument == nil { instrument = i; continue }
                guard slot.state == .observedSource, let label = slot.source,
                      InputAssignment.classifiedMenuTitle(label)?.busOutputAssignment != nil else { return nil }
            }
            return instrument
        }

        private var routingCandidates: [Int: AXUIElement]?

        func nominateRoutingCandidates(from population: SessionPopulationObservation.FreshPopulation) {
            guard population.mixerPresentation?.mode == "all", routingCandidates == nil else { return }
            // Cancel retired the old input owner. Never transfer its slot or
            // binding. Nominate only from live names under the held headers.
            routingCandidates = [:]
            guard let tracks = population.tracks, tracks.count == headers.count,
                  population.strips?.count == strips.count,
                  zip(tracks, headers).allSatisfy({ row, header in
                      guard let owner = row.physicalBinding else { return false }
                      return CFEqual(owner.header, header) && CFEqual(owner.window, window)
                          && owner.document.utf8.elementsEqual(document.utf8)
                  }) else { return }
            var labels: [String?] = []
            for strip in strips {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      case .success(let label?) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: logic.ax)
                else { return }
                labels.append(label)
            }
            let names = tracks.map(\.name)
            for index in headers.indices where index != originalIndex {
                if let i = Self.allViewCandidate(index: index, tracks: names, strips: labels, input: { _ in nil }) {
                    routingCandidates?[index] = strips[i]
                }
            }
        }

        // All interleaves trackless strips with tracks in a different order.
        // A unique label can prioritize a Mixer fallback. It is not a
        // prerequisite for the rail's independent reciprocal selection proof.
        private func allViewCandidates(_ population: SessionPopulationObservation.FreshPopulation)
            -> [Int: AXUIElement] {
            guard let tracks = population.tracks, let rows = population.strips,
                  tracks.count == headers.count, rows.count == strips.count,
                  zip(tracks, headers).allSatisfy({ row, header in
                      guard let owner = row.physicalBinding else { return false }
                      return CFEqual(owner.window, window) && CFEqual(owner.header, header)
                          && owner.document.utf8.elementsEqual(document.utf8)
                  }), zip(rows, strips).allSatisfy({ row, strip in
                      guard let owner = row.physicalBinding else { return false }
                      return CFEqual(owner.window, window) && CFEqual(owner.mixer, mixer)
                          && CFEqual(owner.strip, strip) && owner.document.utf8.elementsEqual(document.utf8)
                  }) else { return [:] }
            var result: [Int: AXUIElement] = [:]
            let names = tracks.map(\.name), labels = rows.map(\.name)
            for index in headers.indices where index != originalIndex {
                guard let candidate = Self.allViewCandidate(index: index, tracks: names, strips: labels,
                                                             input: { rows[$0].inputObservation }),
                      let strip = rows[candidate].physicalBinding?.strip,
                      originalSelectedChild.map({ CFEqual($0, strip) }) != true else { continue }
                result[index] = strip
            }
            return result
        }

        // Independent physical references can survive optional discovery only
        // under the exact retained selection and last owned scroll position.
        // Never adopt a new position, a replacement control or a foreign focus.
        private var independentReadbackEligible = false

        func permitsIndependentStripReadback() -> Bool {
            guard independentReadbackEligible, !lost, effects.navigationPerformed, !preparedPopulationFocusIsActive,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  expectedIndex == originalIndex, let originalSelectedChild, let expectedSelectedChild,
                  CFEqual(originalSelectedChild, expectedSelectedChild), observationFocusIsRestored(),
                  let current = currentViewport(), Self.sameViewport(current, expectedViewport),
                  mixerViewportIsExpected(), permitsRead() else { return false }
            return true
        }

        // A rail no-op on an expanded parent must not start probing its
        // descendants. With passive Mixer custody, try one earlier stack
        // instead. A unique label only orders the challenge. Publication still
        // requires the exact requested header, changed child and verified inverse.
        private func earlierStackChallenge(_ population: SessionPopulationObservation.FreshPopulation?)
            -> (index: Int, strip: AXUIElement)? {
            guard mixerGroupPath != nil, let originalSelectedChild,
                  let population, population.stable, let tracks = population.tracks,
                  let rows = population.strips, tracks.count == headers.count, rows.count == strips.count,
                  tracks[originalIndex].isStackHeader == true, tracks[originalIndex].stackCollapsed == false,
                  zip(tracks, headers).allSatisfy({ track, header in
                      guard let binding = track.physicalBinding else { return false }
                      return CFEqual(binding.header, header) && CFEqual(binding.window, window)
                          && binding.document.utf8.elementsEqual(document.utf8)
                  }) else { return nil }
            for index in 0..<originalIndex where tracks[index].isStackHeader == true && tracks[index].stackCollapsed == false {
                let name = tracks[index].name
                guard !name.isEmpty, tracks.filter({ $0.name == name }).count == 1 else { continue }
                let matches = rows.filter { $0.name == name }
                guard matches.count == 1, let binding = matches.first?.physicalBinding,
                      CFEqual(binding.window, window), CFEqual(binding.mixer, mixer),
                      binding.document.utf8.elementsEqual(document.utf8),
                      !CFEqual(binding.strip, originalSelectedChild),
                      strips.filter({ CFEqual($0, binding.strip) }).count == 1 else { continue }
                return (index, binding.strip)
            }
            return nil
        }

        private func select(_ index: Int, referenceIsCurrent: @Sendable () async -> Bool,
                            stoppingWhen stop: @Sendable () -> Bool,
                            requiresNonStackHeader: Bool = false,
                            earlierStackStrip: AXUIElement? = nil,
                            requestedMixerCandidates: [AXUIElement] = [],
                            allView: Bool = false, owners: Set<Int>? = nil, headerOnly: Bool = false, pressHeader: Bool = false,
                            withinBudget: () -> Bool = { true }) async -> Bool {
            guard stackScroll == nil else { return false }
            let useMixer = !headerOnly && (railSelectionProvenNoEffect || mixerFirst)
            if !useMixer && !pressHeader {
                beginDiagnosticStep(index == originalIndex ? "inverse_rail_write" : "rail_write")
                guard AXHelpers.isAttributeSettable(rail, kAXSelectedChildrenAttribute as String, runtime: logic.ax) == true else { return false }
            }
            guard !lost, !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            captureIdentitiesBeforeFirstWrite()
            guard let beforeViewport = await selectionEntryViewport(
                    referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop),
                  Self.sameViewport(beforeViewport, expectedViewport),
                  permitsRead(), !stop(),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  owned(), selectedChildCustodyMatches(),
                  !requiresNonStackHeader || (AXValueExtractors.extractTrackStackState(from: headers[index],
                    runtime: logic.ax).isStackHeader == false && owned() && selectedChildCustodyMatches()) else { return false }
            if useMixer {
                return await selectThroughHeldMixer(index, referenceIsCurrent: referenceIsCurrent,
                    stoppingWhen: stop, requestedCandidates: requestedMixerCandidates, allView: allView, owners: owners)
            }
            if expectedSelectedChild != nil {
                guard await referenceIsCurrent(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            }
            // A stop callback may itself read or move focus. Run it before the
            // final native proof, never after the selected-child proof alone.
            if expectedMixerViewport != nil {
                guard !stop(), await referenceIsCurrent(), mixerViewportIsExpected() else { return false }
            }
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            // R965-ASSOC-C001: the deciding focus/selection reads in permitsRead
            // can themselves coincide with a document/window switch. Revalidate
            // scoped ownership AFTER them, with no further AX read before write.
            guard withinBudget() else { return false }
            effects.navigationPerformed = true; effects.restoration = "not_restored"
            if !effects.attempted.contains("track_selection") { effects.attempted.append("track_selection") }
            // Logic may re-create the preceding strip during this write; compare its live element.
            let heldPrecedingFocus = expectedFocus, heldPrecedingSelectedChild = expectedSelectedChild
            var precedingFocus: AXUIElement { renewed(heldPrecedingFocus) }
            var precedingSelectedChild: AXUIElement? { heldPrecedingSelectedChild.map(renewed) }
            settlingSelection = true
            defer { settlingSelection = false }
            selectionWrites += 1
            let accepted = pressHeader
                ? AXHelpers.performAction(headers[index], kAXPressAction as String, runtime: logic.ax)
                : AXHelpers.setAttribute(rail, kAXSelectedChildrenAttribute as String, [headers[index]] as CFArray, runtime: logic.ax)
            for attempt in 0...Self.selectionSettlementDelays.count {
                guard owned() else { return false }
                let selectionChanged = Self.exclusiveIndex(headers, ax: logic.ax) == index
                if selectionChanged, !effects.changed.contains("track_selection") {
                    effects.changed.append("track_selection")
                }
                guard let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                      strips.filter({ CFEqual($0, focus) }).count == 1
                        || originalRailFocus.map({ CFEqual($0, focus) }) == true else {
                    return lose()
                }
                if selectionChanged {
                    var selectedChild: AXUIElement?
                    if precedingSelectedChild != nil {
                        guard case .observed(let child) = selectedChildRead() else { return lose() }
                        selectedChild = child
                    } else { selectedChild = nil }
                    // Selection and its Mixer relationship can settle on
                    // different host turns. Do not freeze the old strip as a pair.
                    // Only original held strips are admitted by the guard above.
                    let returning = index == originalIndex
                    let focusPending = returning ? !CFEqual(focus, originalFocus) : CFEqual(focus, precedingFocus)
                    let awaitingOwnFocus: Bool
                    if let selectedChild, let precedingSelectedChild, let originalSelectedChild {
                        let pending = returning ? !CFEqual(selectedChild, originalSelectedChild)
                            : CFEqual(selectedChild, precedingSelectedChild)
                        let passive = originalRailFocus.map { CFEqual(focus, $0) } == true
                        awaitingOwnFocus = pending || (!passive && focusPending)
                    } else { awaitingOwnFocus = focusPending }
                    if awaitingOwnFocus && attempt < Self.selectionSettlementDelays.count {
                        do { try await Task.sleep(for: Self.selectionSettlementDelays[attempt]) } catch { return false }
                        continue
                    }
                    guard let afterViewport = observedCurrentViewport() else {
                        if attempt < Self.selectionSettlementDelays.count {
                            do { try await Task.sleep(for: Self.selectionSettlementDelays[attempt]) } catch { return false }
                            continue
                        }
                        lost = true
                        return false
                    }
                    // The viewport read may coincide with our selected child's
                    // delayed focus landing. Admit only that exact transition,
                    // not another held strip or an unrelated editor. Unchanged
                    // preceding focus remains valid when Logic retains it.
                    guard let settledFocus: AXUIElement = AXHelpers.getAttribute(app,
                        kAXFocusedUIElementAttribute as String, runtime: logic.ax) else {
                        return lose()
                    }
                    if !CFEqual(settledFocus, focus) {
                        guard CFEqual(focus, precedingFocus),
                              let precedingSelectedChild,
                              case .observed(let currentSelectedChild) = selectedChildRead(),
                              !CFEqual(currentSelectedChild, precedingSelectedChild),
                              CFEqual(settledFocus, currentSelectedChild) else {
                            return lose()
                        }
                        selectedChild = currentSelectedChild
                    } else if let priorChild = selectedChild, let precedingSelectedChild,
                              CFEqual(priorChild, precedingSelectedChild),
                              !CFEqual(settledFocus, precedingFocus) {
                        // Focus may settle before its selected-child relationship.
                        // Renew a child that lands during the viewport read only
                        // onto that already observed focus. Retaining the preceding
                        // child is still not a new association witness.
                        guard case .observed(let currentSelectedChild) = selectedChildRead(),
                              CFEqual(currentSelectedChild, priorChild)
                                || CFEqual(currentSelectedChild, settledFocus) else {
                            return lose()
                        }
                        selectedChild = currentSelectedChild
                    }
                    // Logic can select our exact held header while retaining its
                    // original Mixer relationship. Retain that owned transition
                    // for inverse cleanup; observe() still requires a different
                    // challenge strip before publishing any association pair.
                    expectedIndex = index; expectedFocus = settledFocus
                    expectedSelectedChild = selectedChild
                    expectedViewport = afterViewport
                    guard retainMixerViewportAfterOwnedAction() else { return false }
                    return permitsRead() && !stop() && accepted
                }
                if attempt < Self.selectionSettlementDelays.count {
                    do { try await Task.sleep(for: Self.selectionSettlementDelays[attempt]) } catch { return false }
                }
            }
            guard accepted, !lost else {
                if !accepted { logRefusal("rail_write_not_acknowledged") }
                return false
            }
            settlingSelection = false
            if headerOnly { return false }
            railSelectionProvenNoEffect = true
            if allView && index != originalIndex && requestedMixerCandidates.isEmpty && earlierStackStrip == nil { return false }
            return await selectThroughHeldMixer(index, referenceIsCurrent: referenceIsCurrent,
                stoppingWhen: stop, requestedCandidates: requestedMixerCandidates, allView: allView, earlierStackStrip: earlierStackStrip)
        }

        /// The held strip whose name is that of header `index`, when the name is unique among
        /// the headers and among the strips and every name reads. Nomination only.
        private func uniquelyNamedStrip(for index: Int) -> AXUIElement? {
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
            // Reading Help can move the focus in the middle of the walk. A name that needs it nominates nothing.
            let outer = AXHelpers.HelpReadGuard.current
            return AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { outer?.stopped == true })) {
                namedStrip(for: index)
            }
        }

        /// The headers whose names the given strips carry, each name unique on both sides. Nomination only.
        private func uniquelyNamedHeaders(of peers: [AXUIElement]) -> [(index: Int, strip: AXUIElement)] {
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return [] }
            let outer = AXHelpers.HelpReadGuard.current
            return AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { outer?.stopped == true })) {
                guard let (names, labels) = censusNames() else { return [] }
                return peers.compactMap { peer in
                    guard let place = strips.firstIndex(where: { CFEqual($0, peer) }), let label = labels[place],
                          labels.filter({ $0 == label }).count == 1 else { return nil }
                    let owners = names.indices.filter { names[$0].utf8.elementsEqual(label.utf8) }
                    return owners.count == 1 ? (owners[0], peer) : nil
                }
            }
        }

        private func censusNames() -> (names: [String], labels: [String?])? {
            var names: [String] = []
            for header in headers {
                guard case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(
                    from: header, runtime: logic.ax) else { return nil }
                names.append(name)
            }
            var labels: [String?] = []
            for strip in strips {
                guard case .success(let label) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: logic.ax)
                else { return nil }
                labels.append(label)
            }
            return (names, labels)
        }

        private func namedStrip(for index: Int) -> AXUIElement? {
            guard let (names, labels) = censusNames() else { return nil }
            return Self.allViewCandidate(index: index, tracks: names, strips: labels, input: { _ in nil })
                .map { strips[$0] }
        }

        private func canExploreFromSelectedHeader() -> Bool {
            let stack = AXValueExtractors.extractTrackStackState(from: headers[expectedIndex], runtime: logic.ax)
            return stack.isStackHeader == false || stack.collapsed == true
        }

        /// Logic 13 can acknowledge the exact rail setter without moving its
        /// selection. In that measured state, use only this request's held Mixer
        /// children and require the reciprocal child/header transition itself.
        private func selectThroughHeldMixer(_ index: Int,
                                            referenceIsCurrent: @Sendable () async -> Bool,
                                            stoppingWhen stop: @Sendable () -> Bool,
                                            requestedCandidates: [AXUIElement], allView: Bool,
                                            earlierStackStrip: AXUIElement? = nil, owners: Set<Int>? = nil) async -> Bool {
            beginDiagnosticStep(index == originalIndex ? "inverse_mixer_fallback" : "mixer_fallback")
            // An inverse is cleanup even on an expanded parent.
            if index != originalIndex, !canExploreFromSelectedHeader() {
                guard earlierStackStrip != nil, expectedIndex == originalIndex, index < originalIndex,
                      AXValueExtractors.extractTrackStackState(from: headers[originalIndex], runtime: logic.ax).collapsed == false,
                      AXValueExtractors.extractTrackStackState(from: headers[index], runtime: logic.ax).collapsed == false else {
                    logRefusal("expanded_or_unknown_stack")
                    return false
                }
            }
            func refused(_ reason: String) -> Bool {
                Log.info("association_mixer_preflight requested=\(index) reason=\(reason)", subsystem: "ax")
                return false
            }
            guard let precedingChild = expectedSelectedChild else { return refused("no_selected_child") }
            let selection = kAXSelectedChildrenAttribute as String
            var writable = AXHelpers.isAttributeSettable(mixer, selection, runtime: logic.ax)
            if writable != true, railSelectionProvenNoEffect {
                // Wait for the held Mixer after the rail gesture. No setter is
                // retried and the full native custody proof still follows.
                for delay in Self.selectionSettlementDelays {
                    guard !lost, !stop(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                    do { try await Task.sleep(for: delay) } catch { return false }
                    guard !stop(), await referenceIsCurrent(), permitsRead(),
                          (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                    writable = AXHelpers.isAttributeSettable(mixer, selection, runtime: logic.ax)
                    if writable == true { break }
                }
            }
            guard writable == true else { return refused("selection_not_settable") }
            func available(_ strip: AXUIElement) -> Bool {
                !CFEqual(strip, precedingChild) && strips.filter({ CFEqual($0, strip) }).count == 1
            }
            let heldCandidate: AXUIElement
            if let explicit = earlierStackStrip ?? (owners == nil ? nil : requestedCandidates.first) {
                guard available(explicit) else { return refused("stack_candidate_missing") }
                heldCandidate = explicit
            } else if let known = mixerSelectionByHeader[index], available(known) {
                heldCandidate = known
            } else if (!allView || index != originalIndex), let requested = requestedCandidates.first(where: available) {
                heldCandidate = requested
            } else {
                guard !allView, !mixerFirst else { return refused("all_view_candidate_missing") }
                let claimed = mixerSelectionByHeader.filter { $0.key != index }.map(\.value)
                func unclaimed(_ strip: AXUIElement) -> Bool {
                    available(strip) && !claimed.contains(where: { CFEqual($0, strip) })
                }
                // Mixer order is not track order (Logic 13.0.1, 12-28): the first free strip
                // belongs to another header. The name only picks the strip to try; the
                // reciprocal header/child readback below is still the proof.
                let named = uniquelyNamedStrip(for: index).flatMap { unclaimed($0) ? $0 : nil }
                guard let next = named ?? strips.first(where: unclaimed) ?? strips.first(where: available)
                else { return refused("no_candidate") }
                heldCandidate = next
            }
            var candidate: AXUIElement { renewed(heldCandidate) }
            guard !stop(), await referenceIsCurrent(),
                  !stop(), await referenceIsCurrent() else { return refused("reference_or_stop") }
            guard let decidingViewport = await selectionEntryViewport(
                referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop) else { return refused("viewport_unread") }
            guard Self.sameViewport(decidingViewport, expectedViewport) else { return refused("viewport_changed") }
            guard permitsRead(), owned() else { return refused("ownership") }
            guard selectedChildCustodyMatches() else { return refused("selected_child") }
            guard mixerViewportIsExpected() else { return refused("mixer_viewport") }
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return refused("lease") }
            if index != originalIndex, permitsForwardProof?() == false { return false }
            effects.navigationPerformed = true; effects.restoration = "not_restored"
            if !effects.attempted.contains("mixer_selection") { effects.attempted.append("mixer_selection") }
            settlingSelection = true
            defer { settlingSelection = false }
            selectionWrites += 1
            let accepted = AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute as String,
                [candidate] as CFArray, runtime: logic.ax)
            let writtenIndex = strips.firstIndex { CFEqual($0, candidate) }
            var verified = false
            defer {
                if !verified {
                    Log.info("association_mixer_failed requested=\(index) written=\(writtenIndex ?? -1) held=\(expectedIndex) ack=\(accepted)", subsystem: "ax")
                }
            }
            for attempt in 0...Self.selectionSettlementDelays.count {
                guard !stop(), await referenceIsCurrent(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      owned() else { return false }
                let selectedIndex = Self.exclusiveIndex(headers, ax: logic.ax)
                let selectedChild: AXUIElement?
                if case .observed(let child) = selectedChildRead() { selectedChild = child }
                else { selectedChild = nil }
                if let selectedIndex, let selectedChild, CFEqual(selectedChild, candidate) {
                    let observedFocus: AXUIElement? = AXHelpers.getAttribute(app,
                        kAXFocusedUIElementAttribute as String, runtime: logic.ax)
                    let focusLanded = observedFocus.map { focus in
                        CFEqual(focus, candidate) || (originalRailFocus.map({ CFEqual($0, focus) }) == true)
                            // Behind another app, Logic may keep its own focus on the held strip.
                            // The header and the Mixer child are the witness, so only the wait ends.
                            || (!requiresFrontmost && attempt == Self.selectionSettlementDelays.count
                                && logic.focusedApplicationPID() != pid && CFEqual(focus, expectedFocus))
                    } == true
                    let pendingFocus = observedFocus.map { CFEqual($0, expectedFocus) } ?? true
                    // Never wait through a positively observed foreign focus.
                    if observedFocus != nil, !focusLanded, !pendingFocus {
                        lost = true
                        return false
                    }
                    // On 7801 the header can follow the child by 46 ms.
                    if selectedIndex == expectedIndex, selectedIndex != index,
                       attempt < Self.selectionSettlementDelays.count {
                        do { try await waitForMixerSelection(Self.selectionSettlementDelays[attempt]) } catch { return false }
                        continue
                    }
                    guard focusLanded, let focus = observedFocus,
                          let afterViewport = observedCurrentViewport() else {
                        if (focusLanded || pendingFocus), attempt < Self.selectionSettlementDelays.count {
                            do { try await waitForMixerSelection(Self.selectionSettlementDelays[attempt]) } catch { return false }
                            continue
                        }
                        return false
                    }
                    // Even a false acknowledgement, or a transition to another
                    // exact held header, may have changed Logic. Retain that
                    // state only as temporary cleanup custody so observe() can
                    // run the exact original-child inverse. It never becomes a
                    // requested association unless both target and ACK agree.
                    // An owner outside the nomination refuses below, after custody for the inverse.
                    let changed = selectedIndex != expectedIndex
                    expectedIndex = selectedIndex; expectedFocus = focus
                    expectedSelectedChild = candidate
                    expectedViewport = afterViewport
                    if !effects.changed.contains("mixer_selection") { effects.changed.append("mixer_selection") }
                    guard retainMixerViewportAfterOwnedAction() else { return false }
                    let current = permitsRead() && !stop()
                    // The original strip may return its primary owner. Only
                    // the exact retained child and a matching sibling permit
                    // the header inverse. Keep the full held-selection guard.
                    if index == originalIndex, selectedIndex != index, accepted, current,
                       let originalSelectedChild, CFEqual(candidate, originalSelectedChild),
                       case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: headers[index], runtime: logic.ax),
                       !name.isEmpty,
                       case .success(let peer?) = AXValueExtractors.extractTrackNameResult(from: headers[selectedIndex], runtime: logic.ax),
                       peer == name, AXPluginInstanceIdentity.stripName(candidate, runtime: logic.ax) == name,
                       strips.allSatisfy({ strip in
                           if CFEqual(strip, candidate) { return true }
                           guard case .success(let label) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: logic.ax)
                           else { return false }
                           return label != name
                       }), logic.modifiersDown().isEmpty {
                        settlingSelection = false
                        let press = AccessibilityChannel.canPressTrackHeader(headers[index], at: index, runtime: logic, sharedChallenge: true)
                        guard await select(index, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                                           headerOnly: true, pressHeader: press),
                              expectedIndex == index, expectedSelectedChild.map({ CFEqual($0, candidate) }) == true,
                              selectedChildCustodyMatches(), permitsRead() else { return false }
                        verified = true
                        return true
                    }
                    if owners != nil && !changed { return false }
                    if owners?.contains(selectedIndex) ?? (selectedIndex == index), accepted, current {
                        verified = true
                        mixerSelectionByHeader[selectedIndex] = candidate
                        return true
                    }
                    return false
                }
                // Header selection and the selected child settle on different
                // host turns: no exclusive header yet, or the requested header
                // with the preceding child, is a transition still in flight.
                let nominated = selectedIndex.map { owners?.contains($0) ?? ($0 == index) } ?? false
                let inFlight = selectedIndex == nil || (nominated && selectedChild.map({ CFEqual($0, precedingChild) }) != false)
                if inFlight, attempt < Self.selectionSettlementDelays.count {
                    do { try await waitForMixerSelection(Self.selectionSettlementDelays[attempt]) } catch { return false }
                    continue
                }
                // A successful no-op or a transition to a different exact
                // header is not permission to try unrelated strips.
                if selectedIndex != expectedIndex || selectedChild.map({ !CFEqual($0, precedingChild) }) == true {
                    return false
                }
                if attempt < Self.selectionSettlementDelays.count {
                    do { try await waitForMixerSelection(Self.selectionSettlementDelays[attempt]) } catch { return false }
                }
            }
            return false
        }

        /// UI focus may enter only the already observed original physical pair,
        /// never a strip chosen by label, ordinal or an initial selected flag.
        func permitsOriginalMixerFocusTarget(_ pair: Pair) -> Bool {
            guard let retainedTrackBindings, originalHeaderFocus != nil,
                  expectedIndex == originalIndex, pair.track.matches(retainedTrackBindings[originalIndex]),
                  CFEqual(pair.strip.window, window), CFEqual(pair.strip.mixer, mixer),
                  pair.strip.document.utf8.elementsEqual(document.utf8),
                  CFEqual(associationStrip, pair.strip.strip), permitsRead(),
                  passiveStripMatches(pair.strip.strip), owned(), selectedChildCustodyMatches(),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            return true
        }

        /// Reverse only scroll/own-zoom values sampled immediately after our held-rail selections.
        /// A newer viewport, replacement control/path or scope loss ends cleanup authority.
        private func restoreViewport(referenceIsCurrent: @Sendable () async -> Bool,
                                     stoppingWhen stop: @Sendable () -> Bool) async -> Bool {
            beginDiagnosticStep("viewport_restore")
            guard let current = await selectionEntryViewport(
                referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop),
                Self.sameViewport(current, expectedViewport) else { return false }
            for index in viewport.indices where viewport[index].1 != expectedViewport[index].1 {
                let (control, original, _) = viewport[index]
                guard !stop(), await referenceIsCurrent(), permitsRead(),
                      (0...1).contains(original),
                      AXHelpers.isAttributeSettable(control, kAXValueAttribute as String, runtime: logic.ax) == true,
                      let decidingViewport = currentViewport(), Self.sameViewport(decidingViewport, expectedViewport),
                      permitsRead(), owned(), await referenceIsCurrent(), !stop(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                // R965-VIEW-C001: the deciding AX reads can retire the request's
                // reference without changing physical custody. Renew it last,
                // then require pure acquisition/cancellation authority before writing.
                if expectedMixerViewport != nil {
                    guard !stop(), await referenceIsCurrent(), mixerViewportIsExpected(),
                          (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                }
                if !effects.attempted.contains("viewport") { effects.attempted.append("viewport") }
                let accepted = AXHelpers.setAttribute(control, kAXValueAttribute as String,
                    NSNumber(value: original), runtime: logic.ax)
                guard let after = currentViewport() else { return false }
                if after[index].1 == original, !effects.changed.contains("viewport") { effects.changed.append("viewport") }
                guard accepted, after[index].1 == original,
                      zip(after.indices, after).allSatisfy({ entry in
                          entry.0 == index || entry.1.1 == expectedViewport[entry.0].1
                      }), permitsRead(), owned(), !stop() else { return false }
                expectedViewport = after
                guard retainMixerViewportAfterOwnedRestore(of: control, value: original) else { return false }
            }
            return Self.sameViewport(expectedViewport, viewport)
        }

        /// Cleanup of an original passive focus is not an association challenge.
        /// Logic may restore the held selection while retaining the prior strip's
        /// focus; never publish a pair manufactured by this explicit inverse.
        private func restoreOriginalFocus(referenceIsCurrent: @Sendable () async -> Bool,
                                          stoppingWhen stop: @Sendable () -> Bool,
                                          fenceUnobservedPreparation: Bool = false) async -> Bool {
            beginDiagnosticStep("focus_restore")
            guard expectedIndex == originalIndex,
                  fenceUnobservedPreparation || !CFEqual(expectedFocus, originalFocus),
                  !stop(), await referenceIsCurrent() else { return false }
            let originalFocusMatches: Bool
            if let originalRailFocus, CFEqual(originalRailFocus, originalFocus) {
                originalFocusMatches = passiveAssociationFocusMatches(originalFocus)
                    && (railPath.contains(where: { CFEqual($0, originalFocus) })
                        || mixerGroupPath.map { Self.isInspectorStrip($0, ax: logic.ax) } == true)
            } else {
                originalFocusMatches = passiveStripMatches(originalFocus)
                    && Self.path(originalFocus, to: window, ax: logic.ax)
                        .map({ Self.same($0, [originalFocus] + path) }) == true
            }
            guard originalFocusMatches,
                  AXHelpers.isAttributeSettable(originalFocus, kAXFocusedAttribute as String, runtime: logic.ax) == true,
                  let beforeViewport = currentViewport() else {
                return false
            }
            var adoptedDelayedSelectedFocus = false
            if fenceUnobservedPreparation {
                // A selected-child focus acknowledgement can land between the
                // passive rail census above and the full ownership census. The
                // latter can itself consult focus-scoped retained bindings, so
                // classify the exact retained endpoint before running it.
                guard !stop(),
                      let preflightFocus: AXUIElement = AXHelpers.getAttribute(app,
                        kAXFocusedUIElementAttribute as String, runtime: logic.ax) else { return false }
                if let selected = expectedSelectedChild, CFEqual(preflightFocus, selected) {
                    expectedFocus = selected
                    expectedViewport = beforeViewport
                    preparedPopulationFocusIsActive = true
                    adoptedDelayedSelectedFocus = true
                    if !effects.changed.contains("keyboard_focus") {
                        effects.changed.append("keyboard_focus")
                    }
                } else {
                    guard CFEqual(preflightFocus, expectedFocus),
                          Self.sameViewport(beforeViewport, expectedViewport) else { return false }
                }
                guard owned() else { return false }
            } else {
                guard Self.sameViewport(beforeViewport, expectedViewport),
                      permitsRead(), !stop(), owned() else { return false }
            }
            // The final census may retire a reference or move focus while
            // leaving document, population and transport intact. Renew the
            // deciding focus, then scope and reference, after that census.
            guard let decidingFocus: AXUIElement = AXHelpers.getAttribute(app,
                    kAXFocusedUIElementAttribute as String, runtime: logic.ax),
                  Self.exclusiveIndex(headers, ax: logic.ax) == originalIndex,
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
                  let focusedWindow: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute as String, runtime: logic.ax),
                  CFEqual(main, window), CFEqual(focusedWindow, window), currentWindowScopeMatches(),
                  applicationIsCurrent(),
                  await referenceIsCurrent(), !stop(),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  CFEqual(decidingFocus, expectedFocus) else { return false }
            if adoptedDelayedSelectedFocus {
                guard retainMixerViewportAfterOwnedAction(), permitsRead(), !stop(),
                      await referenceIsCurrent(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                    Log.info("Prepared focus preflight refused delayed landing", subsystem: "ax")
                    return false
                }
                let restored = await restoreOriginalFocus(
                    referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
                if !restored {
                    Log.info("Prepared focus preflight could not inverse delayed landing", subsystem: "ax")
                }
                return restored
            }
            if expectedMixerViewport != nil {
                guard !stop(), await referenceIsCurrent(), mixerViewportIsExpected() else { return false }
            }
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            if !effects.attempted.contains("keyboard_focus_restoration") {
                effects.attempted.append("keyboard_focus_restoration")
            }
            guard AXHelpers.setAttribute(originalFocus, kAXFocusedAttribute as String,
                NSNumber(value: true), runtime: logic.ax) else { return false }
            let precedingFocus = expectedFocus
            if fenceUnobservedPreparation {
                for attempt in 0..<4 {
                    // Read the deciding focus before the ordinary owned()
                    // check: a delayed landing is one of the two retained
                    // endpoints, but owned() still expects the rail until we
                    // classify and adopt that exact selected child.
                    guard let focus: AXUIElement = AXHelpers.getAttribute(app,
                            kAXFocusedUIElementAttribute as String, runtime: logic.ax) else { return false }
                    if CFEqual(focus, originalFocus) {
                        guard owned(), let afterViewport = currentViewport(),
                              Self.sameViewport(afterViewport, expectedViewport) else { return false }
                        if attempt == 3 {
                            expectedFocus = originalFocus
                            expectedViewport = afterViewport
                            guard retainMixerViewportAfterOwnedAction(), permitsRead(), !stop(),
                                  await referenceIsCurrent() else { return false }
                            if !effects.changed.contains("keyboard_focus_restoration") {
                                effects.changed.append("keyboard_focus_restoration")
                            }
                            return true
                        }
                        do { try await Task.sleep(for: .milliseconds(30)) } catch { return false }
                        continue
                    }
                    if let selected = expectedSelectedChild, CFEqual(focus, selected),
                       let afterViewport = currentViewport() {
                        expectedFocus = selected
                        expectedViewport = afterViewport
                        preparedPopulationFocusIsActive = true
                        if !effects.changed.contains("keyboard_focus") {
                            effects.changed.append("keyboard_focus")
                        }
                        guard retainMixerViewportAfterOwnedAction() else {
                            Log.info("Prepared focus fence refused delayed landing: viewport custody", subsystem: "ax")
                            return false
                        }
                        guard permitsRead() else {
                            Log.info("Prepared focus fence refused delayed landing: selected focus custody", subsystem: "ax")
                            return false
                        }
                        let restored = await restoreOriginalFocus(
                            referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
                        if !restored {
                            Log.info("Prepared focus fence could not inverse delayed landing", subsystem: "ax")
                        }
                        return restored
                    }
                    lost = true
                    return false
                }
                return false
            }
            for attempt in 0..<3 {
                // As in select(), renew our observed focus before consulting
                // the passive editing guard: it still holds the preceding focus
                // until then. owned() preserves cancellation, deadline, document,
                // transport and complete population custody during this inverse.
                guard owned(),
                      let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String,
                        runtime: logic.ax) else { return false }
                if CFEqual(focus, originalFocus) {
                    guard let afterViewport = currentViewport() else { return false }
                    expectedFocus = originalFocus; expectedViewport = afterViewport
                    guard retainMixerViewportAfterOwnedAction() else { return false }
                    guard permitsRead(), !stop(), await referenceIsCurrent() else { return false }
                    if !effects.changed.contains("keyboard_focus_restoration") {
                        effects.changed.append("keyboard_focus_restoration")
                    }
                    return true
                }
                guard CFEqual(focus, precedingFocus), attempt < 2 else { return lose() }
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
            }
            return false
        }

        /// Idempotent cleanup for the pre-population selected-child focus. It
        /// runs on both stable and interrupted reads and never adopts a newer
        /// focus, selection or viewport as its restoration baseline.
        func restorePreparedPopulationFocus(
            referenceIsCurrent: @Sendable () async -> Bool,
            stoppingWhen stop: @Sendable () -> Bool
        ) async -> Bool {
            guard effects.attempted.contains("mixer_focus_acquisition") else { return true }
            guard !stop(), await referenceIsCurrent() else {
                effects.restoration = "not_restored"
                effects.reason = effects.reason ?? "association_restoration_unverified"
                return false
            }
            var unobservedPreparationFenceRestored: Bool?
            if preparedPopulationFocusRestorationPending,
               !preparedPopulationFocusIsActive {
                guard let focus: AXUIElement = AXHelpers.getAttribute(app,
                        kAXFocusedUIElementAttribute as String, runtime: logic.ax) else {
                    effects.restoration = "not_restored"
                    effects.reason = effects.reason ?? "association_restoration_unverified"
                    return false
                }
                if CFEqual(focus, originalFocus) {
                    guard let current = currentViewport(),
                          Self.sameViewport(current, expectedViewport) else {
                        effects.restoration = "not_restored"
                        effects.reason = effects.reason ?? "association_restoration_unverified"
                        return false
                    }
                    unobservedPreparationFenceRestored = await restoreOriginalFocus(
                        referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                        fenceUnobservedPreparation: true)
                    guard unobservedPreparationFenceRestored == true else {
                        effects.restoration = "not_restored"
                        effects.reason = effects.reason ?? "association_restoration_unverified"
                        return false
                    }
                } else if let selected = expectedSelectedChild,
                          CFEqual(focus, selected),
                          let current = currentViewport() {
                    expectedFocus = selected
                    expectedViewport = current
                    preparedPopulationFocusIsActive = true
                    if !effects.changed.contains("keyboard_focus") {
                        effects.changed.append("keyboard_focus")
                    }
                    guard retainMixerViewportAfterOwnedAction(), permitsRead() else {
                        effects.restoration = "not_restored"
                        effects.reason = effects.reason ?? "association_restoration_unverified"
                        return false
                    }
                } else {
                    effects.restoration = "not_restored"
                    effects.reason = effects.reason ?? "association_restoration_unverified"
                    return false
                }
            }
            let focusRestored: Bool
            if let unobservedPreparationFenceRestored {
                focusRestored = unobservedPreparationFenceRestored
            } else if expectedIndex == originalIndex, CFEqual(expectedFocus, originalFocus) {
                focusRestored = permitsRead()
            } else if expectedIndex == originalIndex {
                focusRestored = await restoreOriginalFocus(
                    referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
            } else { focusRestored = false }
            let viewportRestored: Bool
            if focusRestored {
                viewportRestored = await restoreViewport(
                    referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
            } else { viewportRestored = false }
            guard viewportRestored, CFEqual(expectedFocus, originalFocus),
                  permitsRead(), !stop(), await referenceIsCurrent() else {
                effects.restoration = "not_restored"
                effects.reason = effects.reason ?? "association_restoration_unverified"
                return false
            }
            effects.restoration = "restored"
            preparedPopulationFocusRestorationPending = false
            preparedPopulationFocusIsActive = false
            return true
        }

        /// Cancellation ends publication, not the exact inverse already owned
        /// by selected-child focus preparation. Ignore that cancellation only
        /// while restoring; gate, deadline, project and physical custody are
        /// still enforced by the ordinary restoration implementation.
        func restorePreparedPopulationFocusAfterInterruptedRead(
            referenceIsCurrent: @escaping @Sendable () async -> Bool
        ) async -> Bool {
            await OwnedTrackStackObservationNavigation.duringInterruptedInverse {
                await self.restorePreparedPopulationFocus(
                    referenceIsCurrent: referenceIsCurrent,
                    stoppingWhen: { false })
            }
        }

        /// During a prepared population read, the exact selected child is the
        /// association challenge's temporary inverse. The original rail remains
        /// the request's final restoration duty after the population bookend.
        private func observationFocusIsRestored() -> Bool {
            if preparedPopulationFocusIsActive, let originalSelectedChild {
                return CFEqual(expectedFocus, originalSelectedChild)
            }
            return CFEqual(expectedFocus, originalFocus)
        }

        /// Match the original strip focus or the original passive rail's exact
        /// selected child. These retained facts do not replace permitsRead().
        func hasOriginalSourceFocus(_ source: AXMixerStripBinding.Binding) -> Bool {
            guard !lost, expectedIndex == originalIndex, CFEqual(expectedFocus, originalFocus),
                  CFEqual(source.window, window), CFEqual(source.mixer, mixer),
                  source.document.utf8.elementsEqual(document.utf8),
                  strips.filter({ CFEqual($0, source.strip) }).count == 1 else { return false }
            if CFEqual(originalFocus, source.strip) { return true }
            guard let originalRailFocus, CFEqual(originalRailFocus, originalFocus),
                  originalSelectedChild.map({ CFEqual($0, source.strip) }) == true,
                  expectedSelectedChild.map({ CFEqual($0, source.strip) }) == true else { return false }
            return true
        }

        /// Used only by the post-verified owned-name continuation. The new
        /// owner has kept the old native baseline; these are the existing
        /// guarded inverses, not an assumed ACK or arbitrary focus adoption.
        func restoreCommittedFocus(source: AXMixerStripBinding.Binding, expectedName: String,
                                   transport focusTransport: ExactTrackNameAdapter.NameFocusTransport?,
                                   preservingFootprint: @Sendable () -> Bool,
                                   referenceIsCurrent: @Sendable () async -> Bool,
                                   stoppingWhen stop: @Sendable () -> Bool) async -> Bool {
            guard !stop(), await referenceIsCurrent(), permitsRead() else { return false }
            if !CFEqual(expectedFocus, originalFocus) {
                guard let focusTransport, CFEqual(source.strip, originalFocus), CFEqual(source.mixer, mixer),
                      CFEqual(source.window, window), source.document.utf8.elementsEqual(document.utf8),
                      expectedSelectedChild.map({ CFEqual($0, originalFocus) }) == true,
                      passiveStripMatches(originalFocus),
                      let originalPath = Self.path(originalFocus, to: window, ax: logic.ax),
                      Self.same(originalPath, [originalFocus] + path),
                      preservingFootprint(), !stop(), await referenceIsCurrent() else { return false }
                effects.attempted.append("keyboard_focus_restoration")
                let precedingFocus = expectedFocus
                guard AccessibilityChannel.clickOriginalMixerNamePlate(source: source,
                    expectedName: expectedName, expectedFocus: precedingFocus, runtime: logic,
                    transport: focusTransport, permittingClick: {
                        !stop() && self.permitsRead() && preservingFootprint()
                            && (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                    }) else { return false }
                // Same bounded landing observation as the existing inverse;
                // one click only, never another setter/action on a late landing.
                for attempt in 0..<3 {
                    guard owned(), let focus: AXUIElement = AXHelpers.getAttribute(app,
                        kAXFocusedUIElementAttribute as String, runtime: logic.ax) else { return false }
                    if CFEqual(focus, originalFocus) {
                        guard let afterViewport = currentViewport() else { return false }
                        expectedFocus = originalFocus; expectedViewport = afterViewport
                        guard permitsRead(), preservingFootprint(), !stop(), await referenceIsCurrent() else { return false }
                        effects.changed.append("keyboard_focus_restoration")
                        break
                    }
                    guard CFEqual(focus, precedingFocus), attempt < 2 else { return lose() }
                    do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
                }
            }
            guard await restoreViewport(referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop),
                  CFEqual(expectedFocus, originalFocus), permitsRead(), !stop(), await referenceIsCurrent() else { return false }
            effects.restoration = "restored"
            return true
        }

        // A complete, one-to-one order corroborated by the selected
        // pair. Never use partial matches to fill holes in a challenged walk.
        func orderedPairs(_ population: SessionPopulationObservation.FreshPopulation, allowingStacks: Bool = false) -> [Pair]? {
            guard population.mixerPresentation?.mode == "tracks", let tracks = population.tracks,
                  population.fileTrackCount == tracks.count || (allowingStacks && population.savedDepths?.count == tracks.count),
                  population.trackGap == nil,
                  let rows = population.strips, rows.count >= tracks.count,
                  rows.allSatisfy({ $0.name?.isEmpty == false }),
                  tracks.indices.allSatisfy({ i in
                      (tracks[i].isStackHeader == false || (allowingStacks && population.savedDepths != nil))
                          && tracks[i].name.utf8.elementsEqual((rows[i].name ?? "").utf8)
                  }), let pairs = reportPairs(population, ordered: true), pairs.count == tracks.count else { return nil }
            return pairs.map { Pair(track: $0.track, strip: $0.strip, source: "held_unique_order_selected_child") }
        }

        // Bracketed and shared labels are nominations only. A public report
        // takes just the unique anchors, then challenges unresolved children.
        static func reportMatches(headers: [String], strips: [String], mode: String,
                                  selected: Int, child: Int, navigating: Bool = false, anchorsOnly: Bool = false, ordered: Bool = false) -> [Int: Int]? {
            guard ["all", "tracks"].contains(mode), headers.indices.contains(selected),
                  strips.indices.contains(child), !headers.contains(""), !strips.contains("") else { return nil }
            if ordered {
                guard mode == "tracks", selected == child, strips.count >= headers.count,
                      headers.indices.allSatisfy({ headers[$0].utf8.elementsEqual(strips[$0].utf8) }),
                      strips.dropFirst(headers.count).allSatisfy({ !headers.contains($0) }) else { return nil }
                return Dictionary(uniqueKeysWithValues: headers.indices.map { ($0, $0) })
            }
            let rail = Dictionary(grouping: headers.indices, by: { Array(headers[$0].utf8) })
            let mixer = Dictionary(grouping: strips.indices, by: { Array(strips[$0].utf8) })
            var anchors: [Int: Int] = [:]
            for (key, indices) in rail where indices.count == 1 {
                if let hits = mixer[key], hits.count == 1 { anchors[indices[0]] = hits[0] }
            }
            var result = anchors
            for (key, indices) in rail where !anchorsOnly && indices.count > 1 {
                guard let hits = mixer[key] else { continue }
                guard hits.count == indices.count else { continue }
                for (index, hit) in zip(indices, hits) {
                    guard let left = anchors.keys.filter({ $0 < index }).max(),
                          let right = anchors.keys.filter({ $0 > index }).min(),
                          let lo = anchors[left], let hi = anchors[right], lo < hit, hit < hi,
                          !anchors.values.contains(where: { lo < $0 && $0 < hi }),
                          indices.filter({ left < $0 && $0 < right }).count
                            == hits.filter({ lo < $0 && $0 < hi }).count else { continue }
                    // Compare the whole run, including other repeated labels.
                    // Mixer-only returns and secondary shared headers take no place in it.
                    let names = headers[(left + 1)..<right].map { Array($0.utf8) }
                    let labels = strips[(lo + 1)..<hi].map { Array($0.utf8) }
                    guard names.filter({ (mixer[$0]?.count ?? 0) > 1 })
                        == labels.filter({ rail[$0] != nil && (mixer[$0]?.count ?? 0) > 1 }) else { continue }
                    result[index] = hit
                }
            }
            if navigating, result[selected] == nil, headers[selected].utf8.elementsEqual(strips[child].utf8) {
                return result // The original still needs a changed-header inverse.
            }
            return result[selected] == child ? result : nil
        }

        func reportPairs(_ population: SessionPopulationObservation.FreshPopulation,
                         navigating: Bool = false, anchorsOnly: Bool = false, ordered: Bool = false) -> [Pair]? {
            guard population.stable, let mode = population.mixerPresentation?.mode,
                  let tracks = population.tracks, tracks.count == headers.count,
                  let rows = population.strips, rows.count == strips.count,
                  case .observed(let child) = selectedChildRead(),
                  let selected = strips.firstIndex(where: { CFEqual(child, $0) }),
                  originalSelectedChild.map({ CFEqual(child, $0) }) ?? CFEqual(originalFocus, child),
                  tracks.indices.allSatisfy({ i in
                      guard let owner = tracks[i].physicalBinding else { return false }
                      return tracks[i].selectionReadback == (i == originalIndex)
                          && owner.exposure?.hasEnded != true && CFEqual(owner.window, window)
                          && CFEqual(owner.header, headers[i]) && owner.document.utf8.elementsEqual(document.utf8)
                  }), rows.indices.allSatisfy({ i in
                      guard let owner = rows[i].physicalBinding else { return false }
                      return rows[i].nameReadError == nil && CFEqual(owner.window, window)
                          && CFEqual(owner.mixer, mixer) && CFEqual(owner.strip, strips[i])
                          && owner.document.utf8.elementsEqual(document.utf8)
                  }),
                  let matches = Self.reportMatches(headers: tracks.map(\.name), strips: rows.map { $0.name ?? "" },
                      mode: mode, selected: originalIndex, child: selected, navigating: navigating, anchorsOnly: anchorsOnly, ordered: ordered),
                  permitsRead(), case .observed(let end) = selectedChildRead(), CFEqual(end, child)
            else { return nil }
            var pairs: [Pair] = []
            for i in tracks.indices {
                guard let index = matches[i], let track = tracks[i].physicalBinding,
                      let strip = rows[index].physicalBinding else { continue }
                pairs.append(.init(track: track, strip: strip, source: "held_name_order"))
            }
            // A rail-only host still needs its reciprocal selection walk.
            if navigating, pairs.count < tracks.count,
               AXHelpers.isAttributeSettable(mixer, kAXSelectedChildrenAttribute as String, runtime: logic.ax) != true {
                return nil
            }
            return pairs
        }

        // Only a changed exclusive header identifies the owner. In particular,
        // two adjacent twins can be in opposite orders in Tracks and All.
        func completeReport(_ population: SessionPopulationObservation.FreshPopulation, passive: [Pair],
                            referenceIsCurrent: @Sendable () async -> Bool, stoppingWhen stop: @Sendable () -> Bool,
                            populationReadDuration: Duration = .zero) async -> [Pair] {
            guard let tracks = population.tracks, tracks.count == headers.count,
                  let rows = population.strips, rows.count == strips.count,
                  case .observed(let child) = selectedChildRead(), CFEqual(child, associationStrip) else { return [] }
            if let name = rows.first(where: { $0.physicalBinding.map { CFEqual($0.strip, child) } == true })?.name,
               tracks.filter({ $0.name == name }).count > 1, rows.filter({ $0.name == name }).count == 1 {
                return passive // No inverse to a specific secondary owner.
            }
            let gaps = headers.indices.filter { i in
                i != originalIndex && !passive.contains(where: { CFEqual($0.track.header, headers[i]) })
            }
            let unmatched = Set(gaps.filter { i in !rows.contains(where: { $0.name?.utf8.elementsEqual(tracks[i].name.utf8) == true }) })
            var plan: [Int: Set<Int>] = [:]
            for j in strips.indices where !CFEqual(child, strips[j]) {
                guard !passive.contains(where: { CFEqual($0.strip.strip, strips[j]) }), let name = rows[j].name else { continue }
                let owners = Set(gaps.filter { tracks[$0].name.utf8.elementsEqual(name.utf8) })
                if !owners.isEmpty || !unmatched.isEmpty { plan[j] = owners.isEmpty ? unmatched : owners }
            }
            var peers = Set<Int>()
            if !passive.contains(where: { CFEqual($0.track.header, headers[originalIndex]) }) {
                for peer in passive {
                    guard let i = headers.firstIndex(where: { CFEqual($0, peer.track.header) }),
                          let j = strips.firstIndex(where: { CFEqual($0, peer.strip.strip) }) else { return [] }
                    plan[j] = [i]; peers.insert(j)
                }
            }
            guard !plan.isEmpty else { return passive }
            originalSelectedChild = child; expectedSelectedChild = child
            let found = await observe(referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop, allHeldHeaders: true,
                challengePopulation: population, reportCandidates: plan, inversePeers: peers, populationReadDuration: populationReadDuration)
            guard !lost, effects.reason == nil, !effects.navigationPerformed || effects.restoration == "restored",
                  (passive + found).contains(where: { CFEqual($0.track.header, headers[originalIndex]) }),
                  await referenceIsCurrent(), !stop(), permitsRead(), mixerViewportIsExpected() else { return [] }
            return passive + found.filter { pair in
                !passive.contains(where: { CFEqual($0.track.header, pair.track.header) })
                    && found.filter({ CFEqual($0.track.header, pair.track.header) }).count == 1
            }
        }

        func observe(referenceIsCurrent: @Sendable () async -> Bool,
                     stoppingWhen stop: @Sendable () -> Bool,
                     allHeldHeaders: Bool = false,
                     narrowChallengeHeaders: [AXTrackBinding.Binding] = [],
                     prioritizingHeader: AXTrackBinding.Binding? = nil,
                     prioritizingMixerStrip: AXMixerStripBinding.Binding? = nil,
                     observingPeerHeaders: [AXTrackBinding.Binding]? = nil,
                     observingPeerStrips: [AXMixerStripBinding.Binding]? = nil,
                     challengePopulation: SessionPopulationObservation.FreshPopulation? = nil,
                     reportCandidates: [Int: Set<Int>]? = nil,
                     inversePeers: Set<Int> = [],
                     populationReadDuration: Duration = .zero,
                     collectionNow: @Sendable () -> ContinuousClock.Instant = { .now },
                     settlingSelectedChallenge: @Sendable () async -> Void = {
                         try? await Task.sleep(for: .milliseconds(30))
                     }) async -> [Pair] {
            independentReadbackEligible = false
            if let rows = challengePopulation?.strips {
                guard rows.count == strips.count, zip(rows, strips).allSatisfy({ row, strip in
                    guard let owner = row.physicalBinding else { return false }
                    return CFEqual(owner.window, window) && CFEqual(owner.mixer, mixer)
                        && CFEqual(owner.strip, strip) && owner.document.utf8.elementsEqual(document.utf8)
                }) else {
                    effects.reason = "association_wrong_owner"
                    return []
                }
            }
            let earlierStack = allHeldHeaders && reportCandidates == nil ? earlierStackChallenge(challengePopulation) : nil
            var preferredIndex: Int? = earlierStack?.index
            if let prioritizingHeader {
                guard allHeldHeaders, CFEqual(prioritizingHeader.window, window),
                      prioritizingHeader.document.utf8.elementsEqual(document.utf8),
                      prioritizingHeader.exposure?.hasEnded != true,
                      headers.filter({ CFEqual($0, prioritizingHeader.header) }).count == 1 else {
                    effects.reason = "association_selection_unverified"; return []
                }
                preferredIndex = headers.firstIndex { CFEqual($0, prioritizingHeader.header) }
            }
            var eligibleChallenges = headers.indices.filter { index in
                guard index != originalIndex else { return false }
                return allHeldHeaders || narrowChallengeHeaders.filter { binding in
                    CFEqual(binding.header, headers[index]) && CFEqual(binding.window, window)
                        && binding.document.utf8.elementsEqual(document.utf8)
                        && binding.exposure?.hasEnded != true
                }.count == 1
            }
            if let observingPeerHeaders {
                let requested = Set(headers.indices.filter { index in
                    observingPeerHeaders.contains { peer in
                        CFEqual(peer.window, window) && peer.document.utf8.elementsEqual(document.utf8)
                            && peer.exposure?.hasEnded != true && CFEqual(peer.header, headers[index])
                            && headers.filter({ CFEqual($0, peer.header) }).count == 1
                    }
                })
                eligibleChallenges = eligibleChallenges.filter { requested.contains($0) }
                    + eligibleChallenges.filter { !requested.contains($0) }
            }
            if let preferredIndex, preferredIndex != originalIndex {
                eligibleChallenges.removeAll { $0 == preferredIndex }
                eligibleChallenges.insert(preferredIndex, at: 0)
            }
            // Checked input renewal needs a new reciprocal challenge in the
            // same All view. Nominations do not grant a new pair.
            var proposals = routingCandidates ?? [:]
            if let observingPeerStrips, proposals.isEmpty {
                // Mixer order is not track order (Logic 13.0.1): the first header tried with the first requested strip
                // selected that strip's own header, and the walk ended there. The names only say which header to try
                // with which strip; the reciprocal selection below is still the proof.
                for (index, strip) in uniquelyNamedHeaders(of: observingPeerStrips.map(\.strip)).reversed()
                where eligibleChallenges.contains(index) {
                    proposals[index] = strip
                    eligibleChallenges.removeAll { $0 == index }
                    eligibleChallenges.insert(index, at: 0)
                }
            }
            let allView = allHeldHeaders && (challengePopulation?.mixerPresentation?.mode == "all"
                || routingCandidates != nil)
            if reportCandidates == nil, allView, let population = challengePopulation {
                proposals = allViewCandidates(population)
                if !proposals.isEmpty, preferredIndex == nil, let tracks = population.tracks {
                    // Try a known candidate first in case the rail is inert.
                    // Keep expanded parents ahead of possible members. In All,
                    // selecting a member can add it to the preceding selection,
                    // losing the singleton required for the inverse. An inert
                    // rail already ends exploration on the expanded parent.
                    let hinted = eligibleChallenges.filter { proposals[$0] != nil }
                    let deferred = Set(hinted.filter {
                        tracks[$0].isStackHeader == true && tracks[$0].stackCollapsed != false
                    })
                    eligibleChallenges = hinted.filter { !deferred.contains($0) }
                        + hinted.filter { deferred.contains($0) }
                        + eligibleChallenges.filter { proposals[$0] == nil }
                }
            }
            let firstChallenge = eligibleChallenges.first
            guard let firstChallenge else {
                effects.reason = "association_selection_unverified"; return []
            }
            guard await referenceIsCurrent(), permitsRead(), !stop(), mixerViewportIsExpected() else { return [] }
            // The ordinary viewport census already owns exposed scrollbars.
            // Add the omitted native Mixer axes only when positively discovered;
            // their presence requires a complete, stable geometry baseline.
            let horizontal = mixerViewportPosition(horizontal: true)
            let vertical = mixerViewportPosition(horizontal: false)
            let originalMixerViewport: MixerViewportGeometry?
            if horizontal != nil || vertical != nil {
                guard let geometry = observedMixerViewportGeometry(),
                      MixerViewportGeometry.heldPosition(horizontal, geometry.horizontal),
                      MixerViewportGeometry.heldPosition(vertical, geometry.vertical) else {
                    effects.reason = "association_restoration_unverified"
                    return []
                }
                originalMixerViewport = geometry
                expectedMixerViewport = geometry
            } else {
                guard expectedMixerViewport == nil, permitsRead() else { lost = true; return [] }
                originalMixerViewport = nil
            }
            switch selectedChildRead() {
            case .observed(let child):
                if let originalSelectedChild, !CFEqual(originalSelectedChild, child) {
                    lost = true
                    return []
                }
                originalSelectedChild = child; expectedSelectedChild = child
                mixerSelectionByHeader[originalIndex] = child
                guard permitsRead(), !stop() else { return [] }
            case .unavailable where originalSelectedChild == nil: break
            case .unavailable, .unverified:
                effects.reason = "association_selection_unverified"; return []
            }
            // #1688: sample Mixer capability before an inert rail gesture can change it.
            mixerFirst = reportCandidates != nil
            if !mixerFirst, allHeldHeaders, preferredIndex == nil, observingPeerHeaders == nil, observingPeerStrips == nil,
               let population = challengePopulation, population.stable, let child = originalSelectedChild,
               let tracks = population.tracks, tracks.indices.contains(originalIndex),
               tracks.allSatisfy({ $0.isStackHeader == false }), let rows = population.strips,
               permitsRead(), !stop() {
                let hints = allView ? proposals : allViewCandidates(population)
                let originals = rows.filter { $0.name == tracks[originalIndex].name }
                let focused = CFEqual(expectedFocus, child)
                    || (mixerGroupPath != nil && CFEqual(expectedFocus, originalFocus)
                        && AXHelpers.getRole(expectedFocus, runtime: logic.ax) == kAXLayoutItemRole as String)
                let writable = AXHelpers.isAttributeSettable(mixer, kAXSelectedChildrenAttribute as String, runtime: logic.ax)
                if writable == true, focused, originals.count == 1,
                   let original = originals.first?.physicalBinding, CFEqual(original.strip, child),
                   hints.count == headers.count - 1, hints.values.allSatisfy({ !CFEqual($0, child) }) {
                    proposals = hints
                    mixerFirst = true
                }
            }
            var originalAssociationStrip: AXUIElement { originalSelectedChild ?? originalFocus }
            let challenges = reportCandidates?.keys.filter({ !inversePeers.contains($0) }).sorted()
                ?? (allHeldHeaders ? eligibleChallenges : [firstChallenge])
            var unchanged: [Int: Int] = [:]
            // Reserve time for the inverse and final population recheck.
            let collectionEnd: ContinuousClock.Instant?
            if allHeldHeaders, let context = OperationTraceContext.current, var deadline = context.deadline {
                let start = collectionNow()
                let reserve = max(.zero, populationReadDuration) * 2
                // #1688: request two measured rechecks plus the capped association allowance.
                if populationReadDuration > .zero {
                    _ = context.extendDeadlineOnce(to: start.advanced(by: reserve + Self.associationAllowance))
                    deadline = context.deadline ?? deadline
                }
                let remaining = start.duration(to: deadline)
                guard remaining > reserve else {
                    beginDiagnosticStep("deadline_budget")
                    logRefusal("association_deadline_insufficient")
                    return []
                }
                collectionEnd = start.advanced(by: reserve > .zero ? remaining - reserve : remaining / 4)
            } else { collectionEnd = nil }
            var observed: [(Int, AXUIElement)] = []
            let requestedMixerCandidates: [AXUIElement]
            if let observingPeerStrips {
                guard observingPeerStrips.allSatisfy({ peer in
                    CFEqual(peer.window, window) && CFEqual(peer.mixer, mixer)
                        && peer.document.utf8.elementsEqual(document.utf8)
                        && strips.filter({ CFEqual($0, peer.strip) }).count == 1
                        && observingPeerStrips.filter({ CFEqual($0.strip, peer.strip) }).count == 1
                }) else {
                    effects.reason = "association_selection_unverified"
                    return []
                }
                requestedMixerCandidates = observingPeerStrips.map(\.strip)
            } else { requestedMixerCandidates = [] }
            func requestedPeersWereObserved() -> Bool {
                guard allHeldHeaders, !observed.isEmpty,
                      observingPeerHeaders != nil || observingPeerStrips != nil else { return false }
                if let preferredIndex, preferredIndex != originalIndex,
                   !observed.contains(where: { $0.0 == preferredIndex }) { return false }
                let headersObserved = observingPeerHeaders?.allSatisfy { peer in
                    guard CFEqual(peer.window, window),
                          peer.document.utf8.elementsEqual(document.utf8), peer.exposure?.hasEnded != true,
                          headers.filter({ CFEqual($0, peer.header) }).count == 1,
                          let index = headers.firstIndex(where: { CFEqual($0, peer.header) }) else { return false }
                    // The original relationship still needs its actual changed-
                    // strip return below. This only ends optional discovery;
                    // no pair survives a failed full-custody inverse or viewport.
                    return index == originalIndex || observed.contains(where: { $0.0 == index })
                } ?? true
                guard headersObserved else { return false }
                return observingPeerStrips?.allSatisfy { peer in
                    guard CFEqual(peer.window, window), CFEqual(peer.mixer, mixer),
                          peer.document.utf8.elementsEqual(document.utf8),
                          strips.filter({ CFEqual($0, peer.strip) }).count == 1 else { return false }
                    // Captured physical receivers are expected candidates only.
                    // Their actual singleton header relationships must have
                    // been observed; the original still needs its inverse below.
                    return CFEqual(peer.strip, originalAssociationStrip)
                        || observed.filter({ CFEqual($0.1, peer.strip) }).count == 1
                } ?? true
            }
            var restored = true
            var selectionsVerified = true
            var failedChallenge: (step: String, before: Int?)?
            // The original needs its own changed-strip return.
            var originalPairVerified = !allHeldHeaders && originalRailFocus == nil
            func selectedChildRestored() -> Bool {
                guard let originalSelectedChild, let expectedSelectedChild else { return true }
                return CFEqual(originalSelectedChild, expectedSelectedChild)
            }
            // Retry inert children only from another header. A peer can establish the inverse.
            let walk = challenges + inversePeers.sorted() + (reportCandidates == nil ? [] : challenges)
            for challenge in walk {
                if inversePeers.contains(challenge), !observed.isEmpty { continue }
                if let permitsForwardProof, !observed.isEmpty || !permitsForwardProof() { break }
                if let collectionEnd, collectionNow() >= collectionEnd { break }
                guard await referenceIsCurrent(), !stop() else { restored = false; break }
                // A Mixer probe into an expanded stack can scroll the rail while
                // leaving both selections on the parent. End optional discovery
                // before that probe so the original inverse still owns the viewport.
                if allHeldHeaders, railSelectionProvenNoEffect, !canExploreFromSelectedHeader() { break }
                if let owners = reportCandidates?[challenge] {
                    guard strips.indices.contains(challenge), !observed.contains(where: { CFEqual($0.1, strips[challenge]) }),
                          unchanged[challenge] != expectedIndex, let target = owners.sorted().first(where: { $0 != expectedIndex }),
                          headers.indices.contains(target), target != originalIndex else { continue }
                    let prior = expectedIndex
                    if await select(target, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                                    requestedMixerCandidates: [strips[challenge]], allView: true, owners: owners) {
                        observed.append((expectedIndex, associationStrip))
                    } else if lost || expectedIndex != prior || !permitsRead() {
                        selectionsVerified = false; break
                    } else if permitsForwardProof != nil && !CFEqual(associationStrip, strips[challenge]) {
                        break
                    } else { unchanged[challenge] = prior }
                    continue
                }
                let precedingStrip = associationStrip
                // Order the one fallback write for this header only. Keep the
                // full peer walk and reciprocal proof even when the hint lands.
                // An All-view peer list alone cannot identify this header's strip.
                var candidates = allView ? [] : requestedMixerCandidates
                if challenge == preferredIndex, let hint = prioritizingMixerStrip,
                   CFEqual(hint.window, window), CFEqual(hint.mixer, mixer),
                   hint.document.utf8.elementsEqual(document.utf8),
                   !allView || (!CFEqual(hint.strip, precedingStrip)
                       && strips.filter({ CFEqual($0, hint.strip) }).count == 1
                       && !mixerSelectionByHeader.values.contains(where: { CFEqual($0, hint.strip) })) {
                    candidates.insert(hint.strip, at: 0)
                }
                if let proposal = proposals[challenge] {
                    let candidate = renewed(proposal)
                    if !CFEqual(candidate, precedingStrip),
                       !mixerSelectionByHeader.values.contains(where: { CFEqual($0, candidate) }) {
                        candidates = [candidate]
                    }
                }
                let railOnly = allView && candidates.isEmpty && earlierStack?.index != challenge
                if railOnly && railSelectionProvenNoEffect { continue }
                let advanced = await select(challenge, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                    requiresNonStackHeader: !allHeldHeaders,
                    earlierStackStrip: earlierStack?.index == challenge ? earlierStack?.strip : nil,
                    requestedMixerCandidates: candidates, allView: allView)
                if railOnly && !advanced && railSelectionProvenNoEffect { continue }
                let challengeStrip = associationStrip
                if allHeldHeaders {
                    guard advanced else {
                        failedChallenge = (diagnosticStep, diagnosticSelectionBefore)
                        selectionsVerified = false
                        break
                    }
                    let unchangedStrip = CFEqual(challengeStrip, renewed(precedingStrip))
                    if unchangedStrip { unchangedSelectionHeaders.insert(challenge) }
                    if !unchangedStrip {
                        // The exclusive header and a changed Mixer relationship
                        // are renewed together under full held census
                        // custody. Intermediate proofs need no inverse action.
                        observed.append((challenge, challengeStrip))
                    } else if !CFEqual(renewed(precedingStrip), originalAssociationStrip) {
                        // An unchanged relationship is not alias evidence. Challenge that
                        // header again from the original strip; if it still does
                        // not change strip, leave just this association unknown.
                        guard await referenceIsCurrent(),
                              await select(originalIndex, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                                requestedMixerCandidates: requestedMixerCandidates, allView: allView) else {
                            selectionsVerified = false; break
                        }
                        if !CFEqual(associationStrip, originalAssociationStrip) {
                            // The original selection can retain a still-owned
                            // preceding strip. That is no fresh baseline or pair
                            // proof, but it does not contradict earlier pairs.
                            originalPairVerified = false
                            continue
                        }
                        originalPairVerified = true
                        guard await referenceIsCurrent(),
                              await select(challenge, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                                requestedMixerCandidates: allView ? candidates : requestedMixerCandidates, allView: allView) else {
                            failedChallenge = (diagnosticStep, diagnosticSelectionBefore)
                            selectionsVerified = false; break
                        }
                        if !CFEqual(associationStrip, originalAssociationStrip) { observed.append((challenge, associationStrip)) }
                    }
                    if requestedPeersWereObserved() {
                        if observingPeerHeaders?.isEmpty == true, observingPeerStrips == nil {
                            // A public scalar read requests no optional peers. Logic can
                            // acknowledge the first held selection before its reciprocal
                            // Mixer focus/selected-child relationship has settled. Keep
                            // the existing claim, visit no other header, and require one
                            // delayed exact passive proof before the original inverse.
                            await settlingSelectedChallenge()
                            guard !stop(), await referenceIsCurrent(), permitsRead() else {
                                selectionsVerified = false
                                break
                            }
                        }
                        break
                    }
                    continue
                }
                // A refused challenge can leave the original header selected
                // under another strip. The header alone is not the original
                // selection: write the exact original child back whenever the
                // retained child differs, then verify header, child and focus.
                if expectedIndex == originalIndex, selectedChildRestored() {
                    restored = permitsRead() && observationFocusIsRestored() && selectedChildRestored()
                } else if await referenceIsCurrent() {
                    restored = await select(originalIndex, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop, allView: allView)
                        && observationFocusIsRestored() && selectedChildRestored()
                } else { restored = false }
                if !restored, !lost, expectedIndex == originalIndex, selectedChildRestored() {
                    // As in whole-held collection, restore only our original
                    // passive focus; the inverse itself is never a pair witness.
                    if originalSelectedChild == nil { originalPairVerified = false }
                    restored = await restoreOriginalFocus(referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
                        && selectedChildRestored()
                }
                // Each proof starts at the same original selection/focus. A
                // previous challenge's passive focus cannot identify this header.
                guard restored else { break }
                guard advanced, !CFEqual(challengeStrip, originalAssociationStrip) else {
                    selectionsVerified = false; break
                }
                // A passive rail's selected-child hint becomes a pair only
                // after this actual changed-strip challenge and exact return.
                if originalSelectedChild != nil, CFEqual(associationStrip, originalAssociationStrip) {
                    originalPairVerified = true
                }
                observed.append((challenge, challengeStrip))
            }
            if allHeldHeaders {
                if expectedIndex == originalIndex, selectedChildRestored() {
                    restored = permitsRead() && observationFocusIsRestored() && selectedChildRestored()
                } else if await referenceIsCurrent() {
                    let precedingStrip = associationStrip
                    // Only a header transition back to the original is a pair
                    // witness; restoring the child under an already original
                    // header is cleanup alone.
                    let headerWasOriginal = expectedIndex == originalIndex
                    let returned = await select(originalIndex, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop, allView: allView)
                    if returned, !headerWasOriginal, CFEqual(associationStrip, originalAssociationStrip),
                       !CFEqual(renewed(precedingStrip), originalAssociationStrip) { originalPairVerified = true }
                    restored = returned && observationFocusIsRestored() && selectedChildRestored()
                } else { restored = false }
                if !restored, !lost, expectedIndex == originalIndex {
                    if originalSelectedChild == nil { originalPairVerified = false }
                    restored = await restoreOriginalFocus(referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
                        && selectedChildRestored()
                }
            }
            // A Mixer challenge can reveal only the primary owner. Start each
            // reverse challenge on the restored, unrelated original strip.
            var shared = Set<Int>()
            if reportCandidates != nil, selectionsVerified, restored, !lost,
               let tracks = challengePopulation?.tracks, let rows = challengePopulation?.strips {
                func withinCollection() -> Bool { collectionEnd.map { collectionNow() < $0 } ?? true }
                owners: for (primary, child) in observed {
                    let label = tracks[primary].name
                    guard !label.isEmpty, rows.filter({ $0.name == label }).count == 1,
                          !CFEqual(renewed(child), originalAssociationStrip) else { continue }
                    for other in tracks.indices where tracks[other].name == label && other != originalIndex
                        && !observed.contains(where: { $0.0 == other }) {
                        unresolvedSharedHeaders.insert(other)
                        guard withinCollection() else { break owners }
                        var landed = await select(other, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                                                  headerOnly: true, withinBudget: withinCollection)
                        if !landed, withinCollection(), !lost, !stop(), expectedIndex == originalIndex, selectedChildRestored(),
                           observationFocusIsRestored(), permitsRead(),
                           AccessibilityChannel.canPressTrackHeader(headers[other], at: other, runtime: logic, sharedChallenge: true) {
                            landed = await select(other, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                                                  headerOnly: true, pressHeader: true, withinBudget: withinCollection)
                        }
                        if expectedIndex == other, !CFEqual(associationStrip, renewed(child)),
                           !CFEqual(associationStrip, originalAssociationStrip) {
                            lost = true
                            restored = false
                            break owners
                        }
                        if landed, expectedIndex == other, case .observed(let selected) = selectedChildRead(),
                           CFEqual(selected, renewed(child)), permitsRead() {
                            shared.insert(other)
                            observed.append((other, selected))
                            unresolvedSharedHeaders.remove(other)
                        }
                        if expectedIndex != originalIndex, !lost, await referenceIsCurrent() {
                            restored = await select(originalIndex, referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop,
                                                    allView: allView, headerOnly: selectedChildRestored())
                        }
                        guard !lost, restored, expectedIndex == originalIndex, selectedChildRestored(),
                              observationFocusIsRestored(), permitsRead() else { restored = false; break owners }
                    }
                }
            }
            let inverseVerified: Bool
            if restored { inverseVerified = await restoreViewport(referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop) }
            else { inverseVerified = false }
            let sampledViewport = currentViewport()
            let viewRestored = inverseVerified && (sampledViewport.map { values in
                Self.sameViewport(values, viewport)
            } ?? false)
            guard restored, viewRestored, await referenceIsCurrent(), permitsRead(), !stop() else {
                independentReadbackEligible = allView && restored && !viewRestored
                if independentReadbackEligible { effects.restoration = "not_restored" }
                effects.reason = "association_restoration_unverified"; return []
            }
            if let originalMixerViewport {
                let mixerRestored: Bool
                if mixerViewportIsExpected(), let currentMixerViewport = expectedMixerViewport {
                    if currentMixerViewport.hasSameViewportPosition(as: originalMixerViewport) { mixerRestored = true }
                    else {
                        mixerRestored = await recoverMixerReadability(restoring: originalMixerViewport,
                            referenceIsCurrent: referenceIsCurrent, stoppingWhen: stop)
                    }
                } else { mixerRestored = false }
                guard mixerRestored else {
                    independentReadbackEligible = allView
                    effects.restoration = "not_restored"
                    effects.reason = "association_mixer_viewport_restoration_unverified"
                    return []
                }
                expectedMixerViewport = originalMixerViewport
            }
            effects.restoration = preparedPopulationFocusIsActive || expectedMixerViewport != nil
                ? "not_restored" : "restored"
            if reportCandidates != nil, selectionsVerified, observed.isEmpty {
                effects.restoration = "restored"
                return []
            }
            guard selectionsVerified, !observed.isEmpty else {
                // The inverse has its own diagnostic step. Once it succeeded,
                // report the failed forward step, not the last cleanup read.
                if let failedChallenge {
                    diagnosticStep = failedChallenge.step
                    diagnosticSelectionBefore = failedChallenge.before
                }
                Log.info("Association challenge refused: rail_no_effect=\(railSelectionProvenNoEffect) mixer_attempted=\(effects.attempted.contains("mixer_selection")) verified=\(selectionsVerified) observed=\(observed.count)", subsystem: "ax")
                // A fully restored, unchanged inspection has no pair evidence.
                // The caller must still reacquire and compare the population.
                if allView, !preparedPopulationFocusIsActive {
                    // No pair from a refused walk. The caller rechecks every
                    // physical owner before issuing independent references.
                    independentReadbackEligible = true
                    effects.restoration = "restored"
                    effects.reason = "association_selection_unverified"
                    return []
                }
                if allHeldHeaders, challengePopulation != nil, mixerGroupPath != nil,
                   observed.isEmpty, effects.changed.isEmpty, !preparedPopulationFocusIsActive,
                   expectedIndex == originalIndex, selectedChildRestored() {
                    effects.restoration = "restored"
                    return []
                }
                effects.reason = "association_selection_unverified"; return []
            }
            guard let railRole = AXHelpers.getRole(rail, runtime: logic.ax),
                  [kAXGroupRole, kAXListRole, kAXScrollAreaRole, kAXOutlineRole, kAXTableRole]
                    .contains(where: { railRole == $0 as String }),
                  case .read(let publicationHeaders) = AXLogicProElements.enumerateTrackHeaderRows(in: rail,
                    runtime: logic.ax) else {
                Log.debug("association_publication refused=publication_rail", subsystem: "ax")
                lost = true; effects.reason = "association_selection_unverified"; return []
            }
            retainedTrackBindings?.forEach { $0.exposure?.observeHeaders(publicationHeaders) }
            guard Self.same(headers, publicationHeaders), await referenceIsCurrent(), permitsRead(), !stop() else {
                Log.debug("association_publication refused=publication_headers", subsystem: "ax")
                effects.reason = "association_selection_unverified"; return []
            }
            // A narrow challenge corroborates the requested selection; it does
            // not authorize later routing acquisition on that unselected peer.
            let pairs = ((allHeldHeaders ? observed : []) + (originalPairVerified ? [(originalIndex, originalAssociationStrip)] : [])).map { index, strip in
                Pair(track: retainedTrackBindings?[index]
                        ?? .init(window: window, header: headers[index], document: document, runtime: logic,
                            observedHeaders: publicationHeaders),
                     strip: .init(window: window, mixer: mixer, strip: renewed(strip), document: document),
                     source: shared.contains(index) ? "held_shared_channel" : originalSelectedChild == nil ? "held_exclusive_selection_focus" : "held_exclusive_selection_selected_child")
            }
            // Renew the scope after the binding initializer reads native header shape.
            guard let first = pairs.first, await referenceIsCurrent(),
                  let finalHeaders = readOriginalHeaderPopulation(for: first.track, observingPopulation: { _ in }),
                  Self.same(publicationHeaders, finalHeaders), permitsRead(),
                  await referenceIsCurrent(), !stop() else {
                Log.debug("association_publication refused=final_headers", subsystem: "ax")
                effects.reason = "association_selection_unverified"; return []
            }
            // Recheck omitted native axes after all final callbacks.
            if expectedMixerViewport != nil {
                guard mixerViewportIsExpected(),
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                    effects.reason = "association_mixer_viewport_restoration_unverified"
                    return []
                }
            }
            effects.restoration = preparedPopulationFocusIsActive ? "not_restored" : "restored"
            return pairs
        }
    }
}
