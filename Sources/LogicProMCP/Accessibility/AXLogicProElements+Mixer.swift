import ApplicationServices
import Foundation

/// Process-local AX observation. Never encoded, imported, or reconstructed from a label/index.
enum AXMixerStripBinding {
    struct Binding: @unchecked Sendable {
        let window: AXUIElement
        let mixer: AXUIElement
        let strip: AXUIElement
        let document: String

        var projectPath: String? { AXMixerStripBinding.projectPath(ofDocument: document) }

        func matches(_ other: Binding) -> Bool {
            CFEqual(window, other.window) && CFEqual(mixer, other.mixer) && CFEqual(strip, other.strip)
                && document.utf8.elementsEqual(other.document.utf8)
        }

        private func currentMixerLookup(runtime: AXLogicProElements.Runtime) -> AXLogicProElements.MixerAreaLookup {
            AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime)
        }

        /// Re-read owner and complete current membership, not the cached ordinal or strip name.
        func currentIndex(in observation: AccessibilityChannel.HeldSelectionAssociation,
                          ownedPopup: AXUIElement? = nil) -> Int? {
            observation.readOriginalMixerIndex(for: self, ownedPopup: ownedPopup)
        }

        func currentIndex(runtime: AXLogicProElements.Runtime) -> Int? {
            if case .index(let index) = liveIndex(runtime: runtime) { return index }
            return nil
        }

        /// Where this strip stands in its live Mixer, or the first proof of that which failed, by
        /// name, with what it observed. `currentIndex` is this answer without the reason.
        enum LiveIndex {
            case index(Int)
            case refused(check: String, observed: [String: Any])
        }

        func liveIndex(runtime: AXLogicProElements.Runtime, matching census: [AXUIElement]? = nil) -> LiveIndex {
            func refused(_ check: String, _ observed: [String: Any] = [:]) -> LiveIndex { .refused(check: check, observed: observed) }
            guard !Task.isCancelled else { return refused("cancelled") }
            switch AXLogicProElements.arrangeWindowRead(runtime: runtime) {
            case .found(let currentWindow):
                guard CFEqual(window, currentWindow) else { return refused("arrange_window_changed") }
            case .absent: return refused("arrange_window_absent")
            case .unreadable: return refused("arrange_window_unreadable")
            }
            guard let app = AXLogicProElements.appRoot(runtime: runtime),
                  case .success(.elements(let windows)) = AXHelpers.getAXUIElementArrayRead(
                    app, kAXWindowsAttribute as String, runtime: runtime.ax) else { return refused("app_windows_unreadable") }
            guard windows.contains(where: { CFEqual($0, window) }) else { return refused("window_not_listed") }
            guard case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) else {
                return refused("document_unreadable")
            }
            guard document.utf8.elementsEqual(currentDocument.utf8) else { return refused("document_changed") }
            switch currentMixerLookup(runtime: runtime) {
            case .found(let currentMixer):
                guard CFEqual(mixer, currentMixer) else { return refused("mixer_changed") }
            case .childrenUnread: return refused("mixer_children_unread")
            case .notFound: return refused("mixer_not_found")
            }
            guard let enumeration = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax) else {
                return refused("mixer_census_incomplete")
            }
            if let census, !census.elementsEqual(enumeration.strips, by: { CFEqual($0, $1) }) {
                return refused("mixer_census_changed")
            }
            let matching = enumeration.strips.indices.filter { CFEqual(enumeration.strips[$0], strip) }
            guard matching.count == 1 else {
                return refused(matching.isEmpty ? "strip_not_in_mixer" : "strip_not_unique",
                               ["matches": matching.count, "mixer_strip_count": enumeration.strips.count])
            }
            return .index(matching[0])
        }

        /// This binding, or — when Logic rebuilt the Mixer's elements since it was observed (an
        /// editor opened, the Mixer was redrawn) — the live strip of the same document that holds
        /// the same position and the same name, unique among the live strips (the corroborated
        /// index + name identity). nil when that cannot be proved.
        func refreshed(index: Int, name: String, runtime: AXLogicProElements.Runtime) -> Binding? {
            if currentIndex(runtime: runtime) == index { return self }
            guard case .bound(let candidate) = AXMixerStripBinding.liveStrip(
                index: index, name: name, runtime: runtime,
                acceptingDocument: { document.utf8.elementsEqual($0.utf8) }) else { return nil }
            return candidate
        }
    }

    /// The canonical project path a window's AXDocument URL names, or nil when it names none.
    static func projectPath(ofDocument document: String) -> String? {
        guard let url = URL(string: document), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return ProjectReferenceIssuance.canonicalObservedProjectPath(url.path)
    }

    enum LiveStripLookup {
        case bound(Binding)
        /// The live Mixer read completely, but the strip at `index` is not the only one named so.
        case notAtIndex(liveName: String?, sameNameCount: Int, mixerStripCount: Int)
        /// Something the proof needs did not read (or the document is not the accepted one).
        case unread(String)
    }

    /// The live Mixer strip at position `index` when it carries `name` and no other strip does,
    /// in a front document `acceptingDocument` admits: the corroborated index + name identity.
    static func liveStrip(
        index: Int, name: String, runtime: AXLogicProElements.Runtime,
        acceptingDocument: (String) -> Bool
    ) -> LiveStripLookup {
        guard !Task.isCancelled, !name.isEmpty else { return .unread("cancelled_or_unnamed") }
        guard case .found(let liveWindow) = AXLogicProElements.arrangeWindowRead(runtime: runtime) else {
            return .unread("arrange_window")
        }
        guard case .success(.some(let liveDocument)) = AXLogicProElements.projectPickerDocumentRead(liveWindow, runtime: runtime) else {
            return .unread("document")
        }
        guard acceptingDocument(liveDocument) else { return .unread("document_not_the_project") }
        guard case .found(let liveMixer) = currentMixerLookup(in: liveWindow, runtime: runtime) else { return .unread("mixer") }
        guard let enumeration = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: liveMixer, runtime: runtime.ax) else {
            return .unread("mixer_census")
        }
        let names = enumeration.strips.map { AXPluginInstanceIdentity.stripName($0, runtime: runtime.ax) }
        guard let position = relocatedIndex(heldDocument: liveDocument, liveDocument: liveDocument,
                                            liveNames: names, index: index, name: name) else {
            if names.contains(where: { $0 == nil }) { return .unread("strip_names") }
            return .notAtIndex(liveName: names.indices.contains(index) ? names[index] : nil,
                               sameNameCount: names.filter { $0 == name }.count, mixerStripCount: names.count)
        }
        let candidate = Binding(window: liveWindow, mixer: liveMixer, strip: enumeration.strips[position], document: liveDocument)
        return candidate.currentIndex(runtime: runtime) == position ? .bound(candidate) : .unread("strip_not_live")
    }

    /// The live position that carries a held strip's identity: same document, every live name
    /// read, and the held name at the held position and nowhere else.
    static func relocatedIndex(heldDocument: String, liveDocument: String, liveNames: [String?],
                               index: Int, name: String) -> Int? {
        guard heldDocument.utf8.elementsEqual(liveDocument.utf8), !name.isEmpty,
              liveNames.indices.contains(index), !liveNames.contains(where: { $0 == nil }),
              liveNames[index] == name, liveNames.filter({ $0 == name }).count == 1 else { return nil }
        return index
    }

    @TaskLocal static var current: Binding?
    @TaskLocal static var outputAssociation: AccessibilityChannel.HeldSelectionAssociation.Pair?

    /// The names in strip order, "" for the unnamed Master; shorter than `strips` when one did not read.
    static func stripLabels(_ strips: [AXUIElement], runtime: AXHelpers.Runtime) -> [String] {
        strips.compactMap {
            AXPluginInstanceIdentity.stripName($0, runtime: runtime)
                ?? (AXLogicProElements.isMasterStrip($0, runtime: runtime) ? "" : nil)
        }
    }

    /// Whether `live` is the held population drawn again by Logic: new elements, same strips.
    /// The count and the whole sequence of names agree, and no surviving element stands at
    /// another place. Only then does a position bind a strip, also one of two with the same name.
    /// The caller proves window, document and Mixer. `renamed` is the place of an owned rename.
    static func isRedraw(_ live: [AXUIElement], of held: [AXUIElement], labels: [String],
                         renamed: Int? = nil, runtime: AXHelpers.Runtime) -> Bool {
        guard live.count == held.count, labels.count == held.count,
              held.indices.allSatisfy({ i in
                  live.firstIndex(where: { CFEqual($0, held[i]) }).map { $0 == i } ?? true
              }) else { return false }
        let now = stripLabels(live, runtime: runtime)
        return now.count == labels.count && now.indices.allSatisfy {
            now[$0].utf8.elementsEqual(labels[$0].utf8) || renamed == $0
        }
    }

    /// The Mixer a held strip binding re-derives to prove its owner is current. A caller that
    /// builds a `Binding` uses this same lookup, so `currentIndex` compares like with like.
    static func currentMixerLookup(
        in window: AXUIElement, runtime: AXLogicProElements.Runtime
    ) -> AXLogicProElements.MixerAreaLookup {
        let session = TrackRailSession.selection
        if let mixer = session?.provenMixer(in: window, runtime: runtime) { return .found(mixer) }
        let result = discoverMixer(in: window, runtime: runtime)
        if case .found(let mixer) = result { session?.holdMixer(mixer, window: window, runtime: runtime) }
        return result
    }

    private static func discoverMixer(in window: AXUIElement, runtime: AXLogicProElements.Runtime)
        -> AXLogicProElements.MixerAreaLookup {
        guard runtime.ax.attributeValuesResult != nil else {
            return AXLogicProElements.mixerAreaLookup(in: window, runtime: runtime)
        }
        // Only this held-source proof uses the existing fresh census. The
        // ordinary discovery/poller and older runtimes keep their own path.
        // No earlier discovery or batched value becomes an identity token.
        return (try? AXLogicProElements.mixerPopulationAreaLookup(in: window, runtime: runtime,
            requiresCompleteAbsence: true, checking: {
                if Task.isCancelled { throw SessionPopulationObservation.AcquisitionError.cancelled }
            }))?.lookup ?? .childrenUnread
    }

    enum SelectedChildRead {
        case unavailable, unverified
        case observed(AXUIElement)
    }

    /// The Mixer's selected child: the one relationship between a selected track header and a
    /// strip that the AX tree publishes. Supplied by this exact Mixer owner, not a strip ordinal
    /// or name join. Individual strip AXSelected booleans are not equivalent.
    static func selectedChildRead(
        of mixer: AXUIElement, census: [AXUIElement], runtime: AXHelpers.Runtime,
        permittingRead: () -> Bool = { true }
    ) -> SelectedChildRead {
        let values = AXHelpers.getNonHelpAttributes(mixer, [kAXSelectedChildrenAttribute as String],
            runtime: runtime, permittingRead: permittingRead)
        switch values[0] {
        case .failure(let error) where error.isDefinitiveAbsence: return .unavailable
        case .success(.none): return .unavailable
        case .success(.some(let raw)):
            guard CFGetTypeID(raw) == CFArrayGetTypeID() else { return .unverified }
            let array = unsafeDowncast(raw, to: CFArray.self)
            guard CFArrayGetCount(array) == 1 else { return .unverified }
            let element = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFTypeRef.self)
            guard CFGetTypeID(element) == AXUIElementGetTypeID() else { return .unverified }
            let child = unsafeBitCast(element, to: AXUIElement.self)
            // Renew reciprocal membership after the relationship read: a
            // retired child can retain its old parent and CF identity.
            guard let current = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime),
                  current.strips.count == census.count,
                  zip(current.strips, census).allSatisfy({ CFEqual($0, $1) }),
                  current.strips.filter({ CFEqual($0, child) }).count == 1,
                  let parent: AXUIElement = AXHelpers.getAttribute(child, kAXParentAttribute as String,
                    runtime: runtime), CFEqual(parent, mixer) else { return .unverified }
            return .observed(child)
        default: return .unverified
        }
    }
}

/// The unique input control observed on one physical strip in a captured AX frame.
/// Its source is display evidence only; this custody is never encoded or imported.
struct AXMixerInputSlotBinding: @unchecked Sendable {
    let owner: AXMixerStripBinding.Binding
    let control: AXUIElement
    let source: String

    func matches(_ other: Self) -> Bool {
        owner.matches(other.owner) && CFEqual(control, other.control)
            && source.utf8.elementsEqual(other.source.utf8)
    }
}

/// Native custody for the optional, fixed Type and Number Label; never decoded.
struct AXMixerTypeLabelBinding: @unchecked Sendable {
    let owner: AXMixerStripBinding.Binding
    let control: AXUIElement
    let label: String

    func matches(_ other: Self) -> Bool {
        owner.matches(other.owner) && CFEqual(control, other.control)
            && label.utf8.elementsEqual(other.label.utf8)
    }
}

extension AXLogicProElements {

    /// Direct static Type and Number Label observed on Logic 12.3 (EN).
    /// The editable Name field and Inspector slot Help are deliberately unrelated.
    static func typeNumberLabel(in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production) -> (control: AXUIElement, label: String)? {
        func string(_ element: AXUIElement, _ attribute: String) -> String? {
            guard case .success(.some(let value)) = AXHelpers.getAttributeResult(element, attribute,
                runtime: runtime) as Result<AnyObject?, AXHelpers.AXStatusError>,
                  CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
            return value as? String
        }
        func candidate() -> AXUIElement? {
            guard case .success(let children) = AXHelpers.childrenResult(strip, runtime: runtime) else { return nil }
            var labels: [(control: AXUIElement, description: String)] = []
            for child in children {
                guard let role = string(child, kAXRoleAttribute as String) else { return nil }
                if role == kAXStaticTextRole as String {
                    guard let description = string(child, kAXDescriptionAttribute as String) else { return nil }
                    // A second static text is ambiguous regardless of its description.
                    labels.append((child, description))
                }
            }
            // #1688: being the only static text is not identity. A readout carrying a
            // type-shaped value would otherwise turn a protected strip into an audio one.
            // The description is localized (Apple's MAMixer `label` row): an unshipped locale's
            // description matches no variant and yields no type evidence rather than a guess.
            guard labels.count == 1,
                  AXLocalePolicy.mixerStripTypeNumberLabel.matches(labels[0].description, mode: .exactStrict)
            else { return nil }
            return labels[0].control
        }
        func parentMatches(_ control: AXUIElement) -> Bool {
            guard let parent: AXUIElement = AXHelpers.getAttribute(control,
                kAXParentAttribute as String, runtime: runtime) else { return false }
            return CFEqual(parent, strip)
        }
        guard let control = candidate(), parentMatches(control),
              let first = string(control, kAXValueAttribute as String),
              !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let second = string(control, kAXValueAttribute as String),
              first.utf8.elementsEqual(second.utf8),
              let current = candidate(), CFEqual(control, current), parentMatches(control) else { return nil }
        return (control, first)
    }

    /// Ephemeral read-only control custody from the existing complete send census.
    /// Neither the displayed destination nor a knob level supplies endpoint identity.
    // Copied AX identity values contain no shared mutable Swift storage.
    // Sendability does not replace current control custody or imply atomic AX state.
    struct AssignedSendMenuControl: @unchecked Sendable {
        let ordinal: Int
        let group: AXUIElement
        let list: AXUIElement
        let bypass: AXUIElement
        let sourcePath: [AXUIElement]
        let parentProxy: AXUIElement
        /// The already-sampled sibling knob, never selected by a displayed slot number.
        var level: AXUIElement? = nil

        func matches(_ other: Self) -> Bool {
            ordinal == other.ordinal && CFEqual(group, other.group) && CFEqual(list, other.list)
                && CFEqual(bypass, other.bypass) && CFEqual(parentProxy, other.parentProxy)
                && sourcePath.count == other.sourcePath.count
                && zip(sourcePath, other.sourcePath).allSatisfy { CFEqual($0, $1) }
                && ((level == nil && other.level == nil) || (level != nil && other.level != nil && CFEqual(level!, other.level!)))
        }
    }

    /// A request-local empty anchor from the same complete source walk.
    /// Its current CF/path, not an old occupied ordinal, is the restoration target.
    struct EmptySendMenuControl {
        let control: AXUIElement
        let sourcePath: [AXUIElement]

        func matches(_ other: Self) -> Bool {
            CFEqual(control, other.control) && sourcePath.count == other.sourcePath.count
                && zip(sourcePath, other.sourcePath).allSatisfy { CFEqual($0, $1) }
        }
    }

    /// Shares the existing census-owned assigned control with routing actions.
    /// The ordinal is a census identity, never a physical screen slot or label.
    static func assignedSendMenuControl(in strip: AXUIElement, ordinal: Int,
        runtime: AXHelpers.Runtime = .production) -> AssignedSendMenuControl? {
        assignedSendCensus(in: strip, ordinal: ordinal, runtime: runtime)?.control
    }

    static func assignedSendCensus(in strip: AXUIElement, ordinal: Int, runtime: AXHelpers.Runtime)
        -> (control: AssignedSendMenuControl, slots: [SendSlotObservation])? {
        guard ordinal >= 0 else { return nil }
        var controls: [AssignedSendMenuControl] = []
        guard let slots = sendSlotObservations(in: strip, runtime: runtime,
            observingAssignedGroup: { controls.append($0) }), slots.indices.contains(ordinal),
            slots[ordinal].ordinal == ordinal,
            slots[ordinal].state == .occupiedUnknownDestination else { return nil }
        let matches = controls.filter { $0.ordinal == ordinal }
        guard matches.count == 1, let selected = matches.first,
              controls.filter({ CFEqual($0.list, selected.list) }).count == 1 else { return nil }
        return (selected, slots)
    }
    // MARK: - Mixer

    /// What looking for the Mixer found (#982). A children read that failed at or inside a
    /// Mixer-named container outside the Inspector may have hidden the Mixer's strips, so when no
    /// readable Mixer stands beside it the answer is `childrenUnread`, not `notFound`.
    enum MixerAreaLookup {
        case found(AXUIElement)
        case childrenUnread
        case notFound

        var mixer: AXUIElement? {
            if case let .found(mixer) = self { return mixer }
            return nil
        }

        var childrenUnread: Bool {
            if case .childrenUnread = self { return true }
            return false
        }
    }

    /// Find the mixer area. Nil folds `childrenUnread` into `notFound`; a caller that reports why
    /// the Mixer is missing asks `mixerAreaLookup` instead.
    static func getMixerArea(runtime: Runtime = .production) -> AXUIElement? {
        mixerAreaLookup(runtime: runtime).mixer
    }

    static func mixerAreaLookup(runtime: Runtime = .production) -> MixerAreaLookup {
        guard let window = mainWindow(runtime: runtime) else { return .notFound }
        return mixerAreaLookup(in: window, runtime: runtime)
    }

    static func mixerAreaLookup(
        in window: AXUIElement, runtime: Runtime, requiresCompleteAbsence: Bool = false
    ) -> MixerAreaLookup {
        if requiresCompleteAbsence {
            return (try? mixerPopulationAreaLookup(in: window, runtime: runtime,
                requiresCompleteAbsence: true))?.lookup ?? .childrenUnread
        }
        // The Mixer of Logic 13 stands three levels below the window. Found there, neither the track area nor the
        // strips' controls are walked (#1688).
        if let binding = try? shallowOwnedMixerPopulationAreaBinding(in: window, runtime: runtime) { return .found(binding.mixer) }
        // Preserve the ordinary reader's historical ID-first behavior. Request acquisition
        // uses the same candidate walk below with per-read cancellation checks instead.
        if let mixer = AXHelpers.findDescendant(
            of: window, role: kAXGroupRole, identifier: AXLocalePolicy.controlBarMixerToggle.canonical, outsideContentTables: true, runtime: runtime.ax
        ) { return .found(mixer) }
        if let mixer = AXHelpers.findDescendant(
            of: window, role: kAXScrollAreaRole, identifier: AXLocalePolicy.controlBarMixerToggle.canonical, outsideContentTables: true, runtime: runtime.ax
        ) { return .found(mixer) }
        return (try? mixerPopulationAreaLookup(in: window, runtime: runtime))?.lookup ?? .childrenUnread
    }

    struct MixerAreaBinding {
        let mixer: AXUIElement
        let owners: [AXUIElement]
        var path: [AXUIElement] = []
    }

    static func mixerPopulationAreaLookup(
        in window: AXUIElement, runtime: Runtime, requiresCompleteAbsence: Bool = false,
        observingExposure: AXTrackBinding.Exposure? = nil,
        checking check: () throws -> Void = {}
    ) throws -> (lookup: MixerAreaLookup, binding: MixerAreaBinding?) {
        try check()
        // As in `mixerAreaLookup`: the walk of the whole window takes 0.6 s with 60 tracks, and a folder asks 30 times.
        if !requiresCompleteAbsence, observingExposure == nil,
           let binding = try? shallowOwnedMixerPopulationAreaBinding(in: window, runtime: runtime, checking: check) {
            return (.found(binding.mixer), binding)
        }
        try check()

        // #234: Logic Pro 12.2 exposes the visible bottom Mixer as:
        //   AXGroup(desc:"믹서") -> AXLayoutArea(desc:"믹서") -> AXLayoutItem strips
        // with no AXIdentifier. Logic Pro 12.3 wraps that layout area with an
        // outer AXGroup(desc:"Mixer") and a sibling toolbar AXGroup(desc:"Mixer").
        // Do not fall back to the Inspector's small two-strip "믹서" area; that
        // would make a full mixer read silently return only selected-track +
        // output strips.
        let scan = try mixerAreaCandidates(in: window, runtime: runtime.ax,
            requiresCompleteAbsence: requiresCompleteAbsence, observingExposure: observingExposure, checking: check)
        // Existing fake/older AXIdentifier contracts remain supported, including an empty
        // ID-bound container. They no longer require separate unchecked recursive walks.
        let legacy = scan.candidates.first { $0.legacyRole == (kAXGroupRole as String) }
            ?? scan.candidates.first { $0.legacyRole == (kAXScrollAreaRole as String) }
        let best = legacy ?? scan.candidates
            .sorted { lhs, rhs in
                if lhs.stripCount != rhs.stripCount { return lhs.stripCount > rhs.stripCount }
                return lhs.totalChildCount > rhs.totalChildCount
            }
            .first
        if let best {
            return (.found(best.element), .init(mixer: best.element, owners: best.owners, path: best.path))
        }
        return (scan.sawUnreadMixerContainer || (requiresCompleteAbsence && scan.sawIncompleteAbsence)
            ? .childrenUnread : .notFound, nil)
    }

    /// A bounded version-specific read for callers that may truthfully treat shallow absence as
    /// absence. It preserves readable legacy-ID candidates and unread Mixer status, but never
    /// walks beyond the observed Logic 13 Mixer envelope.
    static func shallowMixerAreaLookup(
        in window: AXUIElement, runtime: Runtime, maximumDepth: Int = 3
    ) -> MixerAreaLookup {
        guard let scan = try? mixerAreaCandidates(
            in: window, runtime: runtime.ax, maximumDepth: maximumDepth,
            requiresCompleteAbsence: false, observingExposure: nil, checking: {}
        ) else { return .childrenUnread }
        let legacy = scan.candidates.first { $0.legacyRole == (kAXGroupRole as String) }
            ?? scan.candidates.first { $0.legacyRole == (kAXScrollAreaRole as String) }
        let best = legacy ?? scan.candidates
            .sorted { lhs, rhs in
                if lhs.stripCount != rhs.stripCount { return lhs.stripCount > rhs.stripCount }
                return lhs.totalChildCount > rhs.totalChildCount
            }
            .first
        if let best { return .found(best.element) }
        return scan.sawUnreadMixerContainer ? .childrenUnread : .notFound
    }

    /// The state poller only needs a positive acquisition before it falls back to the complete
    /// discovery above. Logic 12.3+ exposes the real Mixer as a named outer owner containing a
    /// named population area whose direct children are strips. A bounded first pass can certify
    /// that structure without descending an earlier, unrelated track tree. It deliberately does
    /// not decide absence or accept legacy ID candidates; those retain the complete lookup's
    /// Group-before-ScrollArea ordering and failure semantics.
    static func shallowOwnedMixerPopulationAreaBinding(
        in window: AXUIElement, runtime: Runtime, maximumDepth: Int = 3,
        checking check: () throws -> Void = {}
    ) throws -> MixerAreaBinding? {
        let scan = try mixerAreaCandidates(
            in: window, runtime: runtime.ax, maximumDepth: maximumDepth,
            requiresCompleteAbsence: false, observingExposure: nil, checking: check
        )
        let best = scan.candidates
            .filter { $0.legacyRole == nil && $0.stripCount > 0 && !$0.owners.isEmpty }
            .sorted { lhs, rhs in
                if lhs.stripCount != rhs.stripCount { return lhs.stripCount > rhs.stripCount }
                return lhs.totalChildCount > rhs.totalChildCount
            }
            .first
        return best.map { .init(mixer: $0.element, owners: $0.owners, path: $0.path) }
    }

    /// #107: the per-track volume fader inside the track HEADER (an AXSlider
    /// whose value-indicator reads "Volume"). Same channel parameter as the
    /// mixer-strip fader, but identity-safe — it belongs to exactly track
    /// `index` — and always present without the Mixer being visible. Callers
    /// drive it with AXIncrement/AXDecrement detents, then one-raw AXValue writes
    /// (#973: measured on Logic 12.3.1, a write moves it one raw unit toward it).
    static func findTrackHeaderVolumeFader(at index: Int, runtime: Runtime = .production) -> AXUIElement? {
        guard let header = findTrackHeader(at: index, runtime: runtime) else { return nil }
        return findVolumeFader(in: header, runtime: runtime.ax)
    }

    /// #107: the per-track pan slider inside the track HEADER. Its own
    /// description is empty; the "Pan"/"팬" label lives on its
    /// `AXValueIndicator` child. Falls back to the non-volume slider.
    static func findTrackHeaderPanControl(at index: Int, runtime: Runtime = .production) -> AXUIElement? {
        guard let header = findTrackHeader(at: index, runtime: runtime) else { return nil }
        return findPanControlInHeader(header, runtime: runtime.ax)
    }

    /// Every slider on a header whose children describe it as a pan control, in tree order.
    ///
    /// Split out so a probe can call the SAME predicate the product runs rather than a copy of it.
    /// The copy existed for one commit and is exactly what #628 is a census of: a measurement that
    /// can drift from the code and then disagree with it for a reason unrelated to the tree.
    static func headerPanSliderCandidates(
        among sliders: [AXUIElement],
        runtime: AXHelpers.Runtime = .production
    ) -> [AXUIElement] {
        // This used to run its own predicate — `headerPanHint` against the CHILDREN's
        // `AXDescription` — and `--probe-selection-census` measured it at zero survivors of two
        // sliders on every header, so `findPanControlInHeader` reached its elimination fallback
        // every time.
        //
        // Measured 2026-08-24, Logic 12.x (ko), read off the live tree: the header pan slider has
        // no `AXDescription`, and no `AXIdentifier` — that attribute is absent from the element
        // entirely. What it carries is `AXHelp` = "패닝 노브 및 밸런스 노브".
        //
        // The product already had a predicate that reads that. `sliderText` searches
        // identifier + description + title + HELP, and `sliderPanHint` carries `패닝` and `밸런스`;
        // it is what `findPanControl` uses for mixer strips, where the same census measured one
        // survivor of two. So this was not a missing capability, it was a second, weaker copy of an
        // existing one — used on headers only, and never matching. Deleting the copy is the fix.
        //
        // Checked that it still separates the pair rather than assuming it: the volume fader's
        // searchable text ("볼륨", "볼륨 페이더. …") carries none of `pan` / `panning` / `패닝` /
        // `밸런스`. `sliderText` also excludes send and zoom sliders, which the deleted copy did
        // not — strictly narrower, not wider.
        sliders.filter { slider in
            let candidate = AXResolvableCandidate.make(
                from: slider, ancestors: ["AXLayoutItem"], runtime: runtime)
            return resolve(headerPanSelector, in: [candidate], locale: "any") == .exact(index: 0)
        }
    }

    /// The atlas selector for a track-header pan slider — the FIRST production adoption of
    /// `SelectorAtlas`.
    ///
    /// The atlas had every piece and zero callers, because nothing turned an `AXUIElement` into a
    /// `ResolvableCandidate` and because the scoring could not clear an ordinary threshold without
    /// an `AXIdentifier` Logic does not expose here. Both are fixed, so the rules this site runs are
    /// now the rules the atlas expresses rather than a predicate written beside it.
    ///
    /// The evidence is the measured evidence: `AXHelp` carrying one of `sliderPanHint`'s labels,
    /// and the `0...127` range that separates pan from the volume fader's `0...233` and does not
    /// depend on locale. `failClosed` is the policy — two candidates are a refusal, which is what
    /// `findPanControlInHeader` already does and what ADR-007 requires of a mutating path.
    ///
    /// `locale: "any"` because the alias set is not keyed by locale here: `attributeContainsAny`
    /// carries every measured label at once, which is how `AXLocalePolicy` has always matched.
    static let headerPanSelector = SemanticSelector(
        id: .trackHeaderPanControl,
        requiredRole: kAXSliderRole as String,
        allowedSubroles: [],
        titleAliases: [:],
        ancestorConstraints: [AncestorConstraint(role: "AXLayoutItem")],
        attributePredicates: [
            .attributes([kAXHelpAttribute as String,
                         kAXDescriptionAttribute as String,
                         kAXRoleDescriptionAttribute as String],
                        anyOf: AXLocalePolicy.sliderPanHint.labels, mode: .contains),
            .valueSignature("0...127"),
        ],
        geometryHint: nil,
        minimumConfidence: 0.6,
        ambiguityPolicy: .failClosed
    )

    /// `AXMaxValue` of a track-header pan slider, measured at 127 against the volume fader's 233.
    ///
    /// A value-range signature, so unlike the help text it does not depend on locale. Used only to
    /// separate candidates when the hint leaves more than one — never on its own, because a range
    /// is a weaker claim about identity than a name.
    static let headerPanSliderMaxValue: Double = 127

    /// Header-level pan-slider selection (split out for deterministic testing).
    ///
    /// Only the Korean help string is measured. On a locale whose `AXHelp` carries none of the
    /// hint's variants the predicate yields nothing, and this falls through to elimination exactly
    /// as it did before — so an unmeasured locale is no worse off, and never silently better.
    static func findPanControlInHeader(
        _ header: AXUIElement, runtime: AXHelpers.Runtime = .production,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> AXUIElement? {
        let sliders = AXHelpers.findAllDescendants(of: header, role: kAXSliderRole, maxDepth: 4, runtime: runtime,
            batchingRoleAndChildren: true,
            observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) })
        let candidates = headerPanSliderCandidates(among: sliders, runtime: runtime)

        if candidates.count == 1 { return candidates[0] }

        if candidates.count > 1 {
            // Narrow by the value-range signature before giving up — it does not depend on locale.
            let ranged = candidates.filter { slider in
                let maxValue: Double? = AXHelpers.getAttribute(
                    slider, kAXMaxValueAttribute as String, runtime: runtime)
                return maxValue.map { abs($0 - headerPanSliderMaxValue) < 0.5 } ?? false
            }
            if ranged.count == 1 { return ranged[0] }
            // Refusing, not choosing. Returning the first in tree order is what the census on #628
            // exists to find, and here there is nothing left to distinguish them by.
            Log.info("findPanControlInHeader: \(candidates.count) sliders carry a pan identity and "
                + "\(ranged.count) carry the measured range; refusing rather than picking one",
                subsystem: "ax")
            return nil
        }

        // No slider named itself. Elimination is the last resort, and it is only correct while
        // there are exactly two sliders and the other one IS named — an asymmetry the code relied
        // on without stating. Saying so means a tree where it stops holding leaves a trace.
        //
        // Volume identity is judged over `sliders` itself, not by `findVolumeFader`, which walks
        // the header again. A second walk is a second inventory: a subtree that read once and then
        // read empty left that walk one volume slider to call unique, and elimination handed back
        // the OTHER volume slider as pan.
        let volumes = volumeFaderCandidates(among: sliders, runtime: runtime)
        guard sliders.count == 2, volumes.count == 1 else {
            let counts = "\(sliders.count) sliders, \(volumes.count) volume"
            Log.info("findPanControlInHeader: elimination needs two sliders and one volume identity (\(counts)); refusing",
                     subsystem: "ax")
            return nil
        }
        let volume = volumes[0]
        let eliminated = sliders.first { !CFEqual($0, volume) }
        if eliminated != nil {
            Log.info("findPanControlInHeader: no slider among \(sliders.count) carries a pan "
                + "identity; selecting by elimination against the volume fader", subsystem: "ax")
        }
        return eliminated
    }

    /// The Master strip is the only one with a Dim button (all ten locales of the 2026-12-12 Mixer
    /// censuses). Its name proves nothing: any track can be called Master. Nor does the button's
    /// text alone, because an output slot shows a name the user can give in I/O Labels; so the
    /// strip must also have no slider but its fader, where every strip with an output has a pan knob.
    static func isMasterStrip(_ strip: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        guard let children = childrenIfRead(strip, runtime: runtime) else { return false }
        let roles = children.map { AXHelpers.getRole($0, runtime: runtime) }
        guard !roles.contains(where: { $0 == nil }), roles.filter({ $0 == kAXSliderRole as String }).count == 1 else { return false }
        return zip(children, roles).filter { child, role in
            role == kAXButtonRole as String && AXHelpers.getDescription(child, runtime: runtime)
                .map { AXLocalePolicy.masterStripDimButton.matches($0, mode: .exact) } == true
        }.count == 1
    }

    private struct MixerAreaCandidate {
        let element: AXUIElement
        let stripCount: Int
        let totalChildCount: Int
        let owners: [AXUIElement]
        let path: [AXUIElement]
        let legacyRole: String?
    }

    private static func mixerAreaCandidates(
        in root: AXUIElement,
        runtime: AXHelpers.Runtime,
        maximumDepth: Int = 12,
        requiresCompleteAbsence: Bool,
        observingExposure: AXTrackBinding.Exposure?,
        checking check: () throws -> Void
    ) throws -> (candidates: [MixerAreaCandidate], sawUnreadMixerContainer: Bool, sawIncompleteAbsence: Bool) {
        var candidates: [MixerAreaCandidate] = []
        var sawUnreadMixerContainer = false
        var sawIncompleteAbsence = false
        var remainingNodes = 4096
        _ = try collectMixerAreaCandidates(
            root,
            runtime: runtime,
            depth: 0,
            maximumDepth: maximumDepth,
            ancestorIsInspector: false,
            ancestorIsMixer: false,
            parentRequiresNonStripRole: false,
            leafConstraint: .none,
            ancestors: [],
            owners: [],
            remainingNodes: &remainingNodes,
            requiresCompleteAbsence: requiresCompleteAbsence,
            observingExposure: observingExposure,
            checking: check,
            into: &candidates,
            sawUnreadMixerContainer: &sawUnreadMixerContainer,
            sawIncompleteAbsence: &sawIncompleteAbsence
        )
        return (candidates, sawUnreadMixerContainer, sawIncompleteAbsence)
    }

    private enum MixerLeafConstraint {
        case none, control, region
    }

    private static func collectMixerAreaCandidates(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime,
        depth: Int,
        maximumDepth: Int,
        ancestorIsInspector: Bool,
        ancestorIsMixer: Bool,
        parentRequiresNonStripRole: Bool,
        leafConstraint: MixerLeafConstraint,
        ancestors: [AXUIElement],
        owners: [AXUIElement],
        remainingNodes: inout Int,
        requiresCompleteAbsence: Bool,
        observingExposure: AXTrackBinding.Exposure?,
        checking check: () throws -> Void,
        into candidates: inout [MixerAreaCandidate],
        sawUnreadMixerContainer: inout Bool,
        sawIncompleteAbsence: inout Bool,
        unreadInAncestorCensus: [AXUIElement] = []
    ) throws -> Bool {
        try check()
        guard depth <= maximumDepth else { sawIncompleteAbsence = true; return false }
        guard remainingNodes > 0, !ancestors.contains(where: { CFEqual($0, element) }) else {
            if ancestorIsMixer { sawUnreadMixerContainer = true }
            sawIncompleteAbsence = true
            return false
        }
        remainingNodes -= 1

        // A fresh batch on this exact visited element, not a cached discovery or
        // authority token. Help still runs separately under its per-read guard.
        // Older/injected runtimes retain the original individual status reads.
        let nonHelpAttributes = [kAXRoleAttribute, kAXIdentifierAttribute,
                                 kAXDescriptionAttribute, kAXTitleAttribute, kAXChildrenAttribute] as [String]
        var batchCutoff: Error?
        let permitsBatch: () -> Bool = {
            // One thrown cutoff ends this batch even if a later check
            // would return normally; preserve its first actual cause.
            guard batchCutoff == nil else { return false }
            do { try check(); return true }
            catch { batchCutoff = error; return false }
        }
        // #1565 review: the role is batched alone first, so a table's or outline's AXChildren is
        // never requested; the other four attributes follow in one batch. A failed role batch
        // stands for all five, with no second request.
        var metadataBatch: [Result<AnyObject?, AXHelpers.AXStatusError>]?
        if requiresCompleteAbsence, runtime.attributeValuesResult != nil {
            let roleRead = AXHelpers.getNonHelpAttributes(element, [kAXRoleAttribute as String],
                runtime: runtime, permittingRead: permitsBatch)
            if let batchCutoff { throw batchCutoff }
            switch roleRead[0] {
            case .success(.some(let raw)):
                guard let observed = raw as? String else {
                    // A malformed role already makes this node unreadable; ask nothing more.
                    metadataBatch = Array(repeating: roleRead[0], count: nonHelpAttributes.count)
                    break
                }
                if AXHelpers.contentTableRoles.contains(observed) {
                    observingExposure?.observeRole(element: element, role: observed)
                    return false
                }
                metadataBatch = roleRead + AXHelpers.getNonHelpAttributes(element,
                    Array(nonHelpAttributes.dropFirst()), runtime: runtime, permittingRead: permitsBatch)
            case .success(.none):
                metadataBatch = roleRead + AXHelpers.getNonHelpAttributes(element,
                    Array(nonHelpAttributes.dropFirst()), runtime: runtime, permittingRead: permitsBatch)
            case .failure:
                metadataBatch = Array(repeating: roleRead[0], count: nonHelpAttributes.count)
            }
        }
        if let batchCutoff { throw batchCutoff }

        var sawUnreadCandidateText = false
        func metadata(_ attribute: String, allowUnreadContext: Bool = false,
                      deferCandidateTextFailure: Bool = false) throws -> String? {
            try check()
            if requiresCompleteAbsence {
                let read: Result<AnyObject?, AXHelpers.AXStatusError>
                if let metadataBatch, let index = nonHelpAttributes.firstIndex(of: attribute) {
                    read = metadataBatch[index]
                } else {
                    read = AXHelpers.getAttributeResult(element, attribute, runtime: runtime)
                }
                switch read {
                case .success(.some(let value)):
                    guard let text = value as? String else { sawIncompleteAbsence = true; return nil }
                    return text
                case .success(nil):
                    if attribute == kAXRoleAttribute as String { sawIncompleteAbsence = true }
                    return nil
                case .failure(let error):
                    if !allowUnreadContext && (!error.isDefinitiveAbsence || attribute == kAXRoleAttribute as String) {
                        if deferCandidateTextFailure { sawUnreadCandidateText = true }
                        else { sawIncompleteAbsence = true }
                    }
                    return nil
                }
            }
            return AXHelpers.getAttribute(element, attribute, runtime: runtime)
        }
        let role = try metadata(kAXRoleAttribute)
        observingExposure?.observeRole(element: element, role: role)
        // #1565: a Mixer area is window chrome, never inside a table or outline. Measured with
        // Logic's Browser open, this walk otherwise read identity, title and Help across the
        // Browser's rows and held the Accessibility channel for 26.7 s.
        if let role, AXHelpers.contentTableRoles.contains(role) { return false }
        if parentRequiresNonStripRole, role == (kAXLayoutItemRole as String) {
            sawIncompleteAbsence = true
        }
        // Recheck the shape that justified omitting an ancestor's Help.
        // A region is permitted only at the observed depth under a non-Mixer area.
        let isItem = role == (kAXLayoutItemRole as String)
        if leafConstraint != .none,
           isMixerContainerRole(role) || isItem != (leafConstraint == .region) {
            sawIncompleteAbsence = true
        }
        let identifier = try metadata(kAXIdentifierAttribute)
        let description = try metadata(kAXDescriptionAttribute, deferCandidateTextFailure: role != nil)
        let title = try metadata(kAXTitleAttribute, deferCandidateTextFailure: role != nil)
        // Read the existing child census before deciding whether Inspector Help
        // can affect this node or a subtree. A failed read still hides possible
        // strips; it is never an observed leaf.
        try check()
        let observedChildren: [AXUIElement]?
        if let metadataBatch {
            switch metadataBatch[4] {
            case .success(let value):
                if case .success(let children) = AXHelpers.projectChildrenStatus(.success, value) {
                    observedChildren = children
                } else { observedChildren = nil }
            case .failure(let error): observedChildren = error.isDefinitiveAbsence ? [] : nil
            }
        } else { observedChildren = childrenIfRead(element, runtime: runtime) }
        if let observedChildren { observingExposure?.observeChildren(element: element, children: observedChildren) }
        let canBeEmptyLegacyMixer = identifier == AXLocalePolicy.controlBarMixerToggle.canonical
            && (role == (kAXGroupRole as String) || role == (kAXScrollAreaRole as String))
        // Help only excludes Inspector context; it cannot identify a Mixer. If it
        // is unavailable, conservatively census every descendant instead: that
        // enlarges the search rather than hiding a possible Mixer. Role, possible
        // candidate identity, children and traversal bounds remain strict.
        // A completely observed forest of leaf controls (including a slider's
        // leaf readout/knob) contains no eligible Mixer container or strip.
        // Reading a region's Help can move focus from Tracks to that region.
        // Its resize and loop handles qualify only when observed as leaves.
        // Legacy IDs, unknown reads, other roles and deeper subtrees retain Help.
        let controlRoles = [kAXRadioButtonRole, kAXSplitterRole, kAXDisclosureTriangleRole,
                            kAXCheckBoxRole, kAXButtonRole, kAXSliderRole,
                            kAXTextFieldRole, kAXStaticTextRole, kAXValueIndicatorRole, kAXHandleRole] as [String]
        let scalarLeafRoles = [kAXValueIndicatorRole, kAXSliderRole, kAXStaticTextRole] as [String]
        let regionLeafRoles = [kAXTextFieldRole, kAXHandleRole] as [String]
        let hasMixerName = [identifier, description, title].contains {
            AXLocalePolicy.mixerNamedElement.containsNormalized($0)
        }
        // Help on a populated track area also transfers focus. Its direct
        // items cannot qualify a Mixer unless the area itself can be one.
        let allowsRegions = role == (kAXLayoutAreaRole as String) && description?.isEmpty == false
            && !hasMixerName && !sawUnreadCandidateText && !ancestorIsMixer && leafConstraint == .none
        var regionChildren = false
        var hasOnlyControlLeaves = false
        var censusRoles: [(element: AXUIElement, role: String?)] = []
        // Omission rests on this subtree's census alone. A failed read elsewhere is still
        // reported as incomplete absence but cannot turn focus-moving Help back on; a failed
        // census read of this element or a censused descendant, even by an ancestor, can.
        var censusFailures: [AXUIElement] = []
        let unreadInCensus: (AXUIElement) -> Bool = { e in unreadInAncestorCensus.contains { CFEqual($0, e) } }
        if requiresCompleteAbsence, !unreadInCensus(element), !canBeEmptyLegacyMixer, depth < maximumDepth,
           let observedChildren, observedChildren.count <= remainingNodes {
            hasOnlyControlLeaves = true
            var remainingLeafNodes = remainingNodes - observedChildren.count
            for (index, child) in observedChildren.enumerated() {
                try check()
                let childRole = AXHelpers.getRole(child, runtime: runtime)
                observingExposure?.observeRole(element: child, role: childRole)
                censusRoles.append((child, childRole))
                if unreadInCensus(child) { hasOnlyControlLeaves = false; break }
                if index == 0 { regionChildren = allowsRegions && childRole == (kAXLayoutItemRole as String) }
                guard let childRole,
                      regionChildren ? childRole == (kAXLayoutItemRole as String) : controlRoles.contains(childRole) else {
                    if childRole == nil { sawIncompleteAbsence = true; censusFailures.append(child) }
                    hasOnlyControlLeaves = false
                    break
                }
                try check()
                guard let grandchildren = childrenIfRead(child, runtime: runtime) else {
                    sawIncompleteAbsence = true
                    censusFailures.append(child)
                    hasOnlyControlLeaves = false
                    break
                }
                observingExposure?.observeChildren(element: child, children: grandchildren)
                if !grandchildren.isEmpty {
                    guard regionChildren || childRole == (kAXSliderRole as String), depth + 2 <= maximumDepth,
                          grandchildren.count <= remainingLeafNodes else {
                        hasOnlyControlLeaves = false; break
                    }
                    remainingLeafNodes -= grandchildren.count
                    for grandchild in grandchildren {
                        try check()
                        let grandchildRole = AXHelpers.getRole(grandchild, runtime: runtime)
                        observingExposure?.observeRole(element: grandchild, role: grandchildRole)
                        if unreadInCensus(grandchild) { hasOnlyControlLeaves = false; break }
                        let leafRoles = regionChildren ? regionLeafRoles : scalarLeafRoles
                        guard let grandchildRole, leafRoles.contains(grandchildRole) else {
                            if grandchildRole == nil { sawIncompleteAbsence = true; censusFailures.append(grandchild) }
                            hasOnlyControlLeaves = false; break
                        }
                        try check()
                        guard let leaves = childrenIfRead(grandchild, runtime: runtime) else {
                            sawIncompleteAbsence = true
                            censusFailures.append(grandchild)
                            hasOnlyControlLeaves = false; break
                        }
                        observingExposure?.observeChildren(element: grandchild, children: leaves)
                        if !leaves.isEmpty { hasOnlyControlLeaves = false; break }
                    }
                    if !hasOnlyControlLeaves { break }
                }
            }
        }
        // Omit only side-effecting Help; all metadata, status reads and bounded
        // descendant traversal still run. Performed Help keeps its deciding census.
        // A named container can still qualify on a later strip-role read. Its own
        // Inspector context must not depend on the earlier shape of a child.
        let needsInspectorHelp = canBeEmptyLegacyMixer || (observedChildren?.isEmpty != true
            && (!hasOnlyControlLeaves || (hasMixerName && isMixerContainerRole(role))))
        let help = needsInspectorHelp
            ? try metadata(kAXHelpAttribute, allowUnreadContext: role != nil) : nil
        let text = [identifier, description, title, help].compactMap { $0 }.joined(separator: " ").lowercased()
        let isInspector = ancestorIsInspector
            || AXLocalePolicy.mixerInspectorContext.containsAny(in: text)
        let isMixerContainer = leafConstraint == .none && !isInspector
            && hasMixerName && isMixerContainerRole(role)
        let legacyRole = leafConstraint == .none && !isInspector && identifier == AXLocalePolicy.controlBarMixerToggle.canonical
            && (role == (kAXGroupRole as String) || role == (kAXScrollAreaRole as String)) ? role : nil
        // Performed Help retains its original post-Help deciding census. A
        // failed earlier read is not renewed by a later successful one.
        try check()
        let decidingChildren = needsInspectorHelp && observedChildren != nil
            ? childrenIfRead(element, runtime: runtime) : observedChildren
        guard let children = decidingChildren else {
            sawIncompleteAbsence = true
            if !isInspector, ancestorIsMixer || isMixerContainer { sawUnreadMixerContainer = true }
            return false
        }
        observingExposure?.observeChildren(element: element, children: children)
        // Unread description/title cannot identify a candidate on other roles. An
        // eligible container can match only with a legacy Mixer ID or direct strip
        // children. Use the existing child census's deciding roles, not an earlier
        // probe that can conflict with that census. Unknown roles/children/bounds
        // still make absence incomplete; always visit all descendants.
        let requiresNonStripChildren = sawUnreadCandidateText && !isInspector && isMixerContainerRole(role)
        if requiresNonStripChildren, legacyRole != nil { sawIncompleteAbsence = true }

        // #1606: a candidate's strips are counted from their roles; their subtrees hold controls,
        // never a Mixer. Walking every strip's controls made one discovery read cost O(strips x
        // controls) AX calls (7.7 s on 40 tracks).
        var countedStrips: [AXUIElement] = []
        if isMixerContainer {
            // A candidate is identified only by one consistent reading of its children.
            // A child the census above read in another role makes this count no
            // evidence of a Mixer or of absence, whether or not Help was read.
            var stripCount = 0
            var stripChildren: [AXUIElement] = []
            var contradicted = false
            for child in children {
                try check()
                let childRole = AXHelpers.getRole(child, runtime: runtime)
                observingExposure?.observeRole(element: child, role: childRole)
                if censusRoles.contains(where: { CFEqual($0.element, child) && $0.role != childRole }) {
                    contradicted = true
                }
                if childRole == (kAXLayoutItemRole as String) { stripCount += 1; stripChildren.append(child) }
            }
            if contradicted { sawIncompleteAbsence = true }
            if !contradicted, stripCount > 0 || legacyRole != nil {
                // Only an accepted candidate's strips are skipped below; a contradicted census
                // keeps descending so its absence stays incomplete.
                countedStrips = stripChildren
                candidates.append(MixerAreaCandidate(
                    element: element,
                    stripCount: stripCount,
                    totalChildCount: children.count,
                    owners: owners,
                    path: ancestors + [element],
                    legacyRole: legacyRole
                ))
                // The first legacy Group is already the ID-first lookup's winner.
                // Retain its owner/path without reading unrelated later subtrees.
                // A ScrollArea cannot stop the walk: a later Group takes priority.
                if legacyRole == (kAXGroupRole as String) { return true }
            }
        }

        let childConstraint: MixerLeafConstraint
        if hasOnlyControlLeaves && regionChildren { childConstraint = .region }
        else if leafConstraint != .none || hasOnlyControlLeaves { childConstraint = .control }
        else { childConstraint = .none }
        for child in children where !countedStrips.contains(where: { CFEqual($0, child) }) {
            if try collectMixerAreaCandidates(
                child,
                runtime: runtime,
                depth: depth + 1,
                maximumDepth: maximumDepth,
                ancestorIsInspector: isInspector,
                ancestorIsMixer: !isInspector && (ancestorIsMixer || isMixerContainer),
                parentRequiresNonStripRole: requiresNonStripChildren,
                leafConstraint: childConstraint,
                ancestors: ancestors + [element],
                owners: isMixerContainer ? owners + [element] : owners,
                remainingNodes: &remainingNodes,
                requiresCompleteAbsence: requiresCompleteAbsence,
                observingExposure: observingExposure,
                checking: check,
                into: &candidates,
                sawUnreadMixerContainer: &sawUnreadMixerContainer,
                sawIncompleteAbsence: &sawIncompleteAbsence,
                unreadInAncestorCensus: unreadInAncestorCensus + censusFailures
            ) { return true }
        }
        return false
    }

    static func isMixerContainerRole(_ role: String?) -> Bool {
        guard let role else { return false }
        return role == (kAXGroupRole as String)
            || role == (kAXScrollAreaRole as String)
            || role == "AXLayoutArea"
    }

    struct MixerPresentationRead {
        let presentation: SessionPopulationObservation.MixerPresentation
        let elements: [AXUIElement]
    }

    /// Only sibling toolbar controls belonging to the discovery's retained Mixer owner
    /// can describe the retained strip area. No window-global radio/checkbox fallback.
    static func mixerPresentationRead(
        binding: MixerAreaBinding, runtime: AXHelpers.Runtime, checking check: () throws -> Void
    ) throws -> MixerPresentationRead {
        var result = SessionPopulationObservation.MixerPresentation()
        var elements = [binding.mixer] + binding.owners
        let modeLabels: [(String, AXLocalePolicy.LabelSet)] = [
            ("single", AXLocalePolicy.mixerPresentationSingle),
            ("tracks", AXLocalePolicy.mixerPresentationTracks),
            ("all", AXLocalePolicy.mixerPresentationAll),
        ]
        let filterLabels: [(String, AXLocalePolicy.LabelSet)] = [
            ("audio", AXLocalePolicy.mixerTypeFilterAudio),
            ("instrument", AXLocalePolicy.mixerTypeFilterInstrument),
            ("aux", AXLocalePolicy.mixerTypeFilterAux),
            ("bus", AXLocalePolicy.mixerTypeFilterBus),
            ("input", AXLocalePolicy.mixerTypeFilterInput),
            ("output", AXLocalePolicy.mixerTypeFilterOutput),
            ("master_vca", AXLocalePolicy.mixerTypeFilterMasterVCA),
            ("midi", AXLocalePolicy.mixerTypeFilterMIDI),
        ]
        func text(_ element: AXUIElement, _ attribute: String) throws -> String? {
            try check()
            let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                element, attribute as String, runtime: runtime
            )
            guard case .success(let value) = read else { return nil }
            return value
        }
        /// The description of a toolbar control: "" when it has none, nil when it did not read. Logic 13.0 puts a
        /// second pair of radio buttons there, for the width of the strips, that have no description. A control
        /// without one is none of those looked for; a wanted one that lost its own is then missing from its set.
        func ownDescription(_ control: AXUIElement) throws -> String? {
            try check()
            let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                control, kAXDescriptionAttribute as String, runtime: runtime
            )
            switch read {
            case .success(let value): return value ?? ""
            case .failure(let error): return error.isDefinitiveAbsence ? "" : nil
            }
        }
        func children(_ element: AXUIElement) throws -> [AXUIElement]? {
            try check()
            guard case .success(let values) = AXHelpers.childrenResult(element, runtime: runtime),
                  values.count <= 64, !values.contains(where: { CFEqual($0, element) }) else { return nil }
            return values
        }
        func value(_ element: AXUIElement) throws -> Bool? {
            try check()
            let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                element, kAXValueAttribute as String, runtime: runtime
            )
            guard case .success(let raw?) = read, let number = raw as? NSNumber else { return nil }
            switch number.doubleValue { case 0: return false; case 1: return true; default: return nil }
        }
        guard let owner = binding.owners.last,
              try text(owner, kAXRoleAttribute) == (kAXGroupRole as String),
              let ownerChildren = try children(owner) else {
            return .init(presentation: result, elements: elements)
        }
        // Discovery and presentation are separate AX reads. Re-observe every retained
        // edge from this owner to the inner area, including 12.3's unnamed wrapper.
        guard let ownerIndex = binding.path.lastIndex(where: { CFEqual($0, owner) }),
              let last = binding.path.last, CFEqual(last, binding.mixer),
              ownerIndex + 1 < binding.path.count else {
            return .init(presentation: result, elements: elements)
        }
        let innerPath = Array(binding.path[(ownerIndex + 1)...])
        var membership = ownerChildren
        for (index, descendant) in innerPath.enumerated() {
            guard membership.filter({ CFEqual($0, descendant) }).count == 1 else {
                return .init(presentation: result, elements: elements)
            }
            elements.append(descendant)
            if index + 1 < innerPath.count {
                guard let nested = try children(descendant) else {
                    return .init(presentation: result, elements: elements)
                }
                membership = nested
            }
        }
        var toolbars: [AXUIElement] = []
        for child in ownerChildren {
            guard let role = try text(child, kAXRoleAttribute) else {
                return .init(presentation: result, elements: elements)
            }
            if role == (kAXGroupRole as String) {
                guard let description = try text(child, kAXDescriptionAttribute) else {
                    return .init(presentation: result, elements: elements)
                }
                if AXLocalePolicy.mixerNamedElement.containsNormalized(description) { toolbars.append(child) }
            }
        }
        guard toolbars.count == 1, let toolbar = toolbars.first,
              let groups = try children(toolbar) else {
            return .init(presentation: result, elements: elements)
        }
        elements.append(toolbar)
        var modes: [[(String, AXUIElement)]] = []
        var directModes: [(String, AXUIElement)] = []
        var filters: [[(String, AXUIElement)]] = []
        for group in groups {
            guard let role = try text(group, kAXRoleAttribute) else {
                return .init(presentation: result, elements: elements)
            }
            // Current 12.3 also exposes mode radios directly, alongside width radios.
            // Only exact mode descriptions belong to this set; width selection is not mode.
            if role == (kAXRadioButtonRole as String) {
                elements.append(group)
                guard let description = try ownDescription(group) else {
                    return .init(presentation: result, elements: elements)
                }
                let keys = modeLabels.filter { $0.1.containsNormalized(description) }
                if keys.count == 1 { directModes.append((keys[0].0, group)) }
                continue
            }
            let isModeGroup = role == (kAXRadioGroupRole as String)
            let isFilterGroup = role == (kAXGroupRole as String)
            guard isModeGroup || isFilterGroup else { continue }
            guard let controls = try children(group) else {
                return .init(presentation: result, elements: elements)
            }
            elements.append(group)
            elements.append(contentsOf: controls)
            var matches: [(String, AXUIElement)] = []
            for control in controls {
                guard let controlRole = try text(control, kAXRoleAttribute) else {
                    return .init(presentation: result, elements: elements)
                }
                let expectedRole = isModeGroup ? kAXRadioButtonRole : kAXCheckBoxRole
                guard controlRole == (expectedRole as String) else { continue }
                guard let description = try ownDescription(control) else {
                    return .init(presentation: result, elements: elements)
                }
                let labels = isModeGroup ? modeLabels : filterLabels
                let keys = labels.filter { $0.1.containsNormalized(description) }
                if keys.count == 1 { matches.append((keys[0].0, control)) }
            }
            // A partial or duplicated candidate is retained as a candidate, never discarded
            // so that a second, convenient group could become the apparently unique one.
            if !matches.isEmpty {
                if isModeGroup { modes.append(matches.count == controls.count ? matches : []) }
                else { filters.append(matches.count == controls.count ? matches : []) }
            }
        }
        if !directModes.isEmpty { modes.append(directModes) }
        if modes.count == 1, let controls = modes.first,
           controls.count == modeLabels.count, Set(controls.map { $0.0 }).count == modeLabels.count {
            var selected: [String] = []
            var allRead = true
            for (key, control) in controls {
                if let enabled = try value(control) { if enabled { selected.append(key) } }
                else { allRead = false }
            }
            if allRead, selected.count == 1 { result.mode = selected[0] }
        }
        if filters.count == 1, let controls = filters.first,
           controls.count == filterLabels.count, Set(controls.map { $0.0 }).count == filterLabels.count {
            for (key, control) in controls { result.typeFilters[key] = .some(try value(control)) }
        }
        return .init(presentation: result, elements: elements)
    }

    static func isMixerNamedElement(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let candidates = [
            AXHelpers.getIdentifier(element, runtime: runtime),
            AXHelpers.getDescription(element, runtime: runtime),
            AXHelpers.getTitle(element, runtime: runtime)
        ]
        // `containsNormalized`, not a lowercased reading against `.labels`: the derived members keep
        // Apple's capitals, so `table de mixage` never equalled `Table de mixage` and the Mixer was
        // not found at all on a French or Spanish Logic (#977).
        return candidates.contains { AXLocalePolicy.mixerNamedElement.containsNormalized($0) }
    }

    private static func channelStripLayoutItems(
        _ children: [AXUIElement],
        runtime: AXHelpers.Runtime
    ) -> [AXUIElement] {
        children.filter {
            (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXLayoutItemRole as String)
        }
    }

    /// The Mixer's strips, or nil when its children did not read (#982). Nil is not a Mixer with
    /// no strips: a reader reports it as unknown and a mutating caller refuses.
    static func mixerChannelStrips(
        in mixer: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> [AXUIElement]? {
        stripEnumeration(in: mixer, runtime: runtime)?.strips
    }

    /// The strips, but only when the enumeration read EVERY child (#290).
    ///
    /// `stripEnumeration` has always counted the children whose role would not read, and every
    /// caller threw that count away. The comment on it says what the count is for: a dropped child
    /// moves every later strip down one, and callers address strips by ORDINAL — so a request for
    /// track 0 acts on physical strip 1, and no readback catches it, because the readback reads the
    /// same shifted list.
    ///
    /// This is ADR-007's rule applied to the one place it is already measurable: resolve exactly, or
    /// refuse. A caller that indexes the result of this function is indexing a list that was read
    /// whole.
    static func mixerChannelStripsIfCompletelyRead(
        in mixer: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> (strips: [AXUIElement], unreadableChildren: Int)? {
        guard let enumeration = stripEnumeration(in: mixer, runtime: runtime),
              enumeration.unreadableChildren == 0 else { return nil }
        return enumeration
    }

    /// The strips, plus whether any child's role could not be read.
    ///
    /// A child whose role is unreadable is dropped by the filter, and every later strip then moves
    /// down one. Callers address strips by ORDINAL, so a request for track 0 would act on physical
    /// strip 1 — a wrong-target write that no downstream readback can catch, because the readback
    /// reads the same shifted list. The count is returned so a mutating caller can refuse instead of
    /// addressing a list it cannot trust. A read-only caller may still use the strips.
    ///
    /// Nil when the Mixer's own children did not read (#982). `getChildren` answers that failure
    /// with [], which this function used to enumerate as a Mixer with no strips and zero unreadable
    /// children: a complete read of nothing.
    static func stripEnumeration(
        in mixer: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> (strips: [AXUIElement], unreadableChildren: Int)? {
        childrenIfRead(mixer, runtime: runtime).map { stripEnumeration(children: $0, runtime: runtime) }
    }

    /// An element's children, or nil when they did not read (#982). -25205 and -25212 are answers
    /// that the element has no children, so they read as []; any other failure is unknown, not
    /// empty.
    static func childrenIfRead(_ element: AXUIElement, runtime: AXHelpers.Runtime) -> [AXUIElement]? {
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case let .success(children): return children
        case let .failure(error) where error.isDefinitiveAbsence: return []
        case .failure: return nil
        }
    }

    /// The same enumeration over children the caller already read, so a caller that reads them with
    /// `childrenResult` can tell a failed read from a Mixer with no strips (#972).
    static func stripEnumeration(
        children: [AXUIElement],
        runtime: AXHelpers.Runtime = .production
    ) -> (strips: [AXUIElement], unreadableChildren: Int) {
        var unreadable = 0
        var layoutItems: [AXUIElement] = []
        for child in children {
            guard let role = AXHelpers.getRole(child, runtime: runtime) else {
                unreadable += 1
                continue
            }
            if role == (kAXLayoutItemRole as String) { layoutItems.append(child) }
        }
        return layoutItems.isEmpty
            ? (children, unreadable)
            : (layoutItems, unreadable)
    }

    /// What a channel strip's output slot says it is routed to (#291).
    ///
    /// Returns the slot button's `AXDescription` — measured on Logic Pro 12.3 as "Stereo Output" for
    /// a track going to the main output. `nil` means no output slot was identified, which is the
    /// honest answer on a Logic whose help strings this project has not measured, or on a strip whose
    /// buttons did not read. An absent output is not the same as a track routed nowhere, and callers
    /// are expected to treat it as unknown.
    ///
    /// Sends deliberately have no counterpart here. The send slot is an `AXButton` described only as
    /// "send button", and an empty one exposes no `AXValue`, `AXValueDescription` or `AXTitle` — so
    /// there is nothing to read a destination from, and this file does not pretend otherwise.
    static func outputSlotDestination(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> String? {
        guard case .destination(let value) = outputSlotRead(in: strip, runtime: runtime).reading else {
            return nil
        }
        return value
    }

    /// The output slot's button itself (#291 R2): the element `logic_mixer set_output_verified`
    /// presses to open the strip's output popup.
    ///
    /// Uses the same status-preserving unique-control selection as `outputSlotDestination`.
    /// An unread possible competitor or repeated output control cannot supply either a label or
    /// a button to press. Each call is one read, not an atomic snapshot across separate calls.
    static func outputSlotButton(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> AXUIElement? {
        let read = outputSlotRead(in: strip, runtime: runtime)
        guard case .destination = read.reading else { return nil }
        return read.control
    }

    /// The three answers the legacy optional helpers fold into nil, kept apart for callers whose
    /// evidence must distinguish a positively absent output control from an unreadable one.
    enum OutputSlotReading: Equatable, Sendable {
        case destination(String)
        case noSlot
        case unreadable
    }

    static func outputSlotReading(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> OutputSlotReading {
        outputSlotRead(in: strip, runtime: runtime).reading
    }

    /// Keep the deciding label and its sole control together. A failed deciding read or omitted
    /// subtree cannot establish uniqueness, even when an earlier output button read successfully.
    /// This is display/control evidence only, not destination endpoint identity.
    private static func outputSlotRead(
        in strip: AXUIElement, runtime: AXHelpers.Runtime
    ) -> (reading: OutputSlotReading, control: AXUIElement?) {
        guard let walk = preOrderDescendants(of: strip, maxDepth: 4, runtime: runtime),
              let slots = StripSlots(walk.filter { $0.depth == 1 }.map(\.element), runtime: runtime) else {
            return (.unreadable, nil)
        }
        var possibleUnmeasuredOutput = false
        var found: (destination: String, control: AXUIElement)?
        for visit in walk {
            if visit.depth == 4 {
                guard let children = childrenIfRead(visit.element, runtime: runtime), children.isEmpty else {
                    return (.unreadable, nil)
                }
            }
            guard case let .success(role) = slotDecidingString(
                visit.element, kAXRoleAttribute as String, runtime: runtime
            ) else { return (.unreadable, nil) }
            guard role == (kAXButtonRole as String) else { continue }
            guard let kind = slots.kind(visit.element, runtime: runtime) else { return (.unreadable, nil) }
            guard kind == .output else {
                guard kind != .input, kind != .send else { continue }
                // A slot whose Help wording is not in the measured set may still carry a known
                // destination or generic Output caption. It denies absence but grants no output;
                // a separate, sole measured output control remains the deciding control.
                guard case let .success(description) = slotDecidingString(
                    visit.element, kAXDescriptionAttribute as String, runtime: runtime
                ), case let .success(title) = slotDecidingString(
                    visit.element, kAXTitleAttribute as String, runtime: runtime
                ) else { return (.unreadable, nil) }
                if [description, title].compactMap({ $0 }).contains(where: { value in
                    AXLocalePolicy.outputPopupOutputSubmenuTitle.matches(value, mode: .exact)
                        || RoutingGraphPublication.classifyOutputLabel(value).0 != .unclassified
                }) { possibleUnmeasuredOutput = true }
                continue
            }
            guard found == nil,
                  case let .success(description) = slotDecidingString(
                    visit.element, kAXDescriptionAttribute as String, runtime: runtime
                  ), let description, !description.isEmpty else { return (.unreadable, nil) }
            found = (description, visit.element)
        }
        if let found { return (.destination(found.destination), found.control) }
        return possibleUnmeasuredOutput ? (.unreadable, nil) : (.noSlot, nil)
    }

    /// Legacy display read of the first input slot. Checked reads also exclude competing sources.
    static func inputSlotSource(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> String? {
        guard let walk = preOrderDescendants(of: strip, maxDepth: 4, runtime: runtime),
              let slots = StripSlots(walk.filter { $0.depth == 1 }.map(\.element), runtime: runtime),
              let button = walk.first(where: {
                  AXHelpers.getRole($0.element, runtime: runtime) == kAXButtonRole as String
                      && slots.kind($0.element, runtime: runtime) == .input
              }), let value = AXHelpers.getDescription(button.element, runtime: runtime), !value.isEmpty else { return nil }
        return value
    }

    /// The three answers `inputSlotSource` folds into `nil`, kept apart (#291 R2).
    enum InputSlotReading: Equatable, Sendable {
        /// The sole recognised slot's description, with no unread possible competitor.
        case source(String)
        /// Every element in the walk read, no button's help named the input slot, and no button
        /// whose help named none of the input, output and send slots is described as a bus or
        /// retains an unpopulated input caption in its description or title; the
        /// bounded walk also established that it omitted no descendants: a
        /// software instrument strip, or one whose unrecognised buttons all name something else.
        case noSlot
        /// A children, role or help read in the walk failed; the slot was found and named nothing;
        /// the description or title of a button whose help named no known slot failed to read; or such a
        /// button retains an unpopulated input caption or is described as a bus — possibly
        /// another input slot whose help wording this project's LabelSet does not know; or
        /// matching slots repeat or descendants exceed the bound.
        case unreadable
    }

    /// `inputSlotSource` with "no input slot" told apart from "did not read", for a caller whose
    /// safety depends on the difference: `set_output_verified` treats a strip with no input slot
    /// as one no bus can feed, which it may do only when that absence was read.
    ///
    /// The walk and depth of `slotButton`, taken through `preOrderDescendants` and
    /// `slotDecidingString`, so -25205 and -25212 are answers and any other failed read makes the
    /// reading `.unreadable` instead of passing the element over.
    ///
    /// `.noSlot` is an absence that was established, not a keyword that failed to match (#1062
    /// review R2-02): every `AXButton` whose help (nil counts) names none of the input, output and
    /// send slots has its `AXDescription` read, and if any is described as a bus
    /// (`RoutingGraphPublication.classifyOutputLabel` gives `.bus`) the reading is `.unreadable`,
    /// because an input slot whose help wording is not in the LabelSet would read exactly so. A
    /// description that answers -25205/-25212 is no description; any other failure is
    /// `.unreadable`. Measured on Logic 12.3 ko, 2026-09-29, three strips (Inspector, "오디오 1",
    /// "Aux 1"): the input slot's help is identical on the audio and aux strip and its description
    /// is the source ("버스 2", "버스 1"); the other buttons are described 음소거, 솔로, 녹음, 모니터링,
    /// 피크 레벨 측정기, 목록, Stereo Output, 보내기 버튼, 오디오 플러그인, 채널 모드, EQ,
    /// 게인 축소 측정기, 설정, 라이브러리 표시기 — none a bus label.
    static func inputSlotReading(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> InputSlotReading {
        inputSlotRead(in: strip, runtime: runtime).reading
    }

    /// The same status-preserving walk also returns its sole deciding input control.
    static func inputSlotRead(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> (reading: InputSlotReading, control: AXUIElement?) {
        guard let walk = preOrderDescendants(of: strip, maxDepth: 4, runtime: runtime),
              let slots = StripSlots(walk.filter { $0.depth == 1 }.map(\.element), runtime: runtime) else {
            return (.unreadable, nil)
        }
        var unidentifiedButtonNamesBus = false
        var source: String?
        var control: AXUIElement?
        for visit in walk {
            // A truncated subtree cannot establish absence or uniqueness. The output reader
            // checks the same boundary rather than accepting a candidate ahead of unseen children.
            if visit.depth == 4 {
                guard let children = childrenIfRead(visit.element, runtime: runtime), children.isEmpty else {
                    return (.unreadable, nil)
                }
            }
            guard case let .success(role) = slotDecidingString(
                visit.element, kAXRoleAttribute as String, runtime: runtime
            ) else { return (.unreadable, nil) }
            guard role == (kAXButtonRole as String) else { continue }
            guard let kind = slots.kind(visit.element, runtime: runtime) else { return (.unreadable, nil) }
            guard kind == .input else {
                guard kind != .output, kind != .send else { continue }
                guard case let .success(description) = slotDecidingString(
                    visit.element, kAXDescriptionAttribute as String, runtime: runtime
                ) else { return (.unreadable, nil) }
                // An offscreen input button can retain only the localized generic caption,
                // without help or a source label. It may deny absence, never grant source
                // or control authority. Preserve failures in either possible caption read.
                if let description,
                   AXLocalePolicy.unassignedInputSlotLabel.matches(description, mode: .exact) {
                    return (.unreadable, nil)
                }
                guard case let .success(title) = slotDecidingString(
                    visit.element, kAXTitleAttribute as String, runtime: runtime
                ) else { return (.unreadable, nil) }
                if let title,
                   AXLocalePolicy.unassignedInputSlotLabel.matches(title, mode: .exact) {
                    return (.unreadable, nil)
                }
                if let description,
                   RoutingGraphPublication.classifyOutputLabel(description).0 == .bus {
                    unidentifiedButtonNamesBus = true
                }
                continue
            }
            guard source == nil,
                  case let .success(description) = slotDecidingString(
                    visit.element, kAXDescriptionAttribute as String, runtime: runtime
                  ), let description,
                  !description.isEmpty else {
                return (.unreadable, nil)
            }
            source = description
            control = visit.element
        }
        guard !unidentifiedButtonNamesBus else { return (.unreadable, nil) }
        return (source.map(InputSlotReading.source) ?? .noSlot, control)
    }

    // MARK: - Send slots (#291)

    /// Each send slot on a channel strip and whether it is OCCUPIED, or `nil` when the strip's
    /// descendants could not be read.
    ///
    /// Two shapes are read, and only the second has been seen on a running Logic.
    ///
    /// Measured 2026-09-27 on Logic 12.3 (6674), ko and en, on the same strip before and after a
    /// send was assigned
    /// (`docs/observations/2026-09-27-an-assigned-send-is-a-group-named-by-its-destination-beside-its-knob.json`):
    /// an EMPTY send slot is an `AXButton` whose help begins with the send-slot title and which is
    /// described only as `send button`. An ASSIGNED send is not that button. It is an `AXGroup`
    /// with no help, described by the destination (`B256` in English, `버스 256` in Korean), whose
    /// children are a bypass checkbox and a list button, and whose NEXT SIBLING is an `AXSlider`
    /// whose help begins with the send-level-knob title. Assigning the send also gave every strip
    /// in the Mixer a further empty send button, and on the assigned strip that empty button comes
    /// FIRST in the walk: the strip's children run bottom to top on screen.
    /// With multiple assigned sends, the groups can precede ALL their knobs. A same-parent run
    /// after an empty send button is occupied when every group has the measured checkbox/button
    /// child shape and the following send-knob run has the same cardinality. This establishes
    /// occupancy, not a group-to-knob pairing: levels remain unknown for that multi-group run
    /// (`sendLevelCensus` reads them by the row on screen).
    ///
    /// The first shape — a send-slot button whose pre-order successor is that knob — is what the
    /// 2026-09-13 record described. The 2026-09-27 dumps did not reproduce it in either language:
    /// the button before the knob was the new EMPTY slot with the group between them. It is still
    /// read, because a knob right after a send button can only mean that button's send, and
    /// dropping it would turn such a strip, were Logic ever to draw one, from occupied to empty.
    ///
    /// Every occupied slot still reads `occupiedUnknownDestination`. A qualified assigned group
    /// can carry its own raw description (measured `B256`/`버스 256`, and `Bus 1` in en-US).
    /// Preserve that display verbatim, without parsing or joining it to an endpoint. The legacy
    /// button/knob shape has no group display; `occupiedKnownDestination` is never produced here.
    ///
    /// Occupancy is decided by the PRESENCE of the knob, never by its level: a send at minus
    /// infinity or under automation is still a send. `levelRaw` is the knob's `AXValue` when it is
    /// a finite number and `levelDescription` its `AXValueDescription` when readable; neither
    /// decides anything.
    ///
    /// Three answers are kept apart. `nil`: the list itself is unknown. Either a children read at
    /// or below the strip failed, or a read that decides whether an element is a send slot at all
    /// failed — the role of any element in the walk, the help of a button, or the help of a slider
    /// beside a group. Each of those could be a slot nobody saw: an assigned send whose knob will
    /// not give its help would otherwise read as the empty slot before it and nothing else, a list
    /// that claims to be whole and is one short. In every one of those reads -25205 and -25212 are
    /// answers and not failures — no children, no role, no help — so a slider with no help is not
    /// the knob. `[]`: the walk completed and met no send slot of either shape. `.unreadable` on
    /// one slot: its button matched but the element after it would not say whether it is the
    /// knob, so occupancy is unknown for that slot alone; the slot keeps its ordinal so the next is
    /// not renumbered. (A successor whose ROLE will not read may itself be an assigned send's
    /// group, and the walk reaches it next and returns `nil`.)
    ///
    /// The ordinal is the index among send slots of both shapes in this walk — the same pre-order,
    /// the same depth, as `slotDescription` — and not a slot number Logic assigns; on the measured
    /// strip it runs opposite to the order on screen. Like the checked output reader, this one
    /// does not pass over an element whose role or help will not read: a send slot passed over is
    /// a slot missing from a list that says it is whole.
    static func sendSlotObservations(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production,
        observingAssignedGroup: ((AssignedSendMenuControl) -> Void)? = nil,
        observingEmptySlot: ((EmptySendMenuControl) -> Void)? = nil,
        observingClusteredKnobs: ((_ ordinals: [Int], _ knobs: [AXUIElement]) -> Void)? = nil
    ) -> [SendSlotObservation]? {
        guard let walk = preOrderDescendants(of: strip, maxDepth: 4, runtime: runtime),
              let slots = StripSlots(walk.filter { $0.depth == 1 }.map(\.element), runtime: runtime) else {
            return nil
        }
        var observations: [SendSlotObservation] = []
        var consumedGroups: Set<Int> = []
        var recognizedControls: [AXUIElement] = []
        var assignedControls: [AssignedSendMenuControl] = []
        var emptyControls: [EmptySendMenuControl] = []
        var clusters: [(ordinals: [Int], knobs: [AXUIElement])] = []
        // This path comes from the already-read source walk, not a later AXParent lookup
        // that could adopt a group after it migrated to another strip.
        func sourcePath(at index: Int) -> [AXUIElement]? {
            var path = [walk[index].element]
            var cursor = index
            var depth = walk[index].depth
            while depth > 1 {
                guard let parentIndex = (0..<cursor).last(where: { walk[$0].depth == depth - 1 }),
                      !path.contains(where: { CFEqual($0, walk[parentIndex].element) }) else { return nil }
                path.append(walk[parentIndex].element)
                cursor = parentIndex
                depth -= 1
            }
            guard !path.contains(where: { CFEqual($0, strip) }) else { return nil }
            return path + [strip]
        }
        func claim(_ controls: [AXUIElement]) -> Bool {
            for offset in controls.indices {
                if recognizedControls.contains(where: { CFEqual($0, controls[offset]) })
                    || controls[..<offset].contains(where: { CFEqual($0, controls[offset]) }) { return false }
            }
            recognizedControls.append(contentsOf: controls)
            return true
        }
        func retainMenuControl(at index: Int, ordinal: Int, bypass: AXUIElement, level: AXUIElement? = nil) {
            guard observingAssignedGroup != nil, let path = sourcePath(at: index),
                  let children = childrenIfRead(walk[index].element, runtime: runtime), children.count == 2,
                  CFEqual(children[0], bypass),
                  let proxy: AXUIElement = AXHelpers.getAttribute(walk[index].element, kAXParentAttribute as String, runtime: runtime),
                  let peers = childrenIfRead(proxy, runtime: runtime),
                  peers.filter({ CFEqual($0, walk[index].element) }).count == 1 else { return }
            assignedControls.append(AssignedSendMenuControl(ordinal: ordinal, group: walk[index].element,
                list: children[1], bypass: bypass, sourcePath: path, parentProxy: proxy, level: level))
        }
        func sendAnchor(before index: Int) -> Bool? {
            var previous = index - 1
            while previous >= 0, walk[previous].depth > walk[index].depth { previous -= 1 }
            guard previous >= 0, walk[previous].depth == walk[index].depth else { return false }
            guard case let .success(role) = slotDecidingString(
                walk[previous].element, kAXRoleAttribute as String, runtime: runtime
            ) else { return nil }
            guard role == kAXButtonRole as String else { return false }
            return slots.kind(walk[previous].element, runtime: runtime).map { $0 == .send }
        }
        let rowPairs: [Int: Int]
        switch sendLayout(of: walk, slots: slots, runtime: runtime) {
        case .listed: rowPairs = [:]
        case .displaced(let pairs): rowPairs = pairs
        case .unread: return nil
        }
        var displacedOrdinals: [Int] = [], displacedKnobs: [AXUIElement] = []
        for (index, visit) in walk.enumerated() {
            guard case let .success(role) = slotDecidingString(
                visit.element, kAXRoleAttribute as String, runtime: runtime
            ) else { return nil }
            if !rowPairs.isEmpty {
                if let knob = rowPairs[index].map({ walk[$0].element }) {
                    var bypassControl: AXUIElement?
                    guard assignedSendGroupShape(visit.element, runtime: runtime, observingBypass: { bypassControl = $0 }) == true,
                          let bypassControl, claim([visit.element, knob, bypassControl]) else { return nil }
                    let originalParent: AXUIElement? = AXHelpers.getAttribute(visit.element, kAXParentAttribute as String, runtime: runtime)
                    // One Send reports its level. Several keep the contract of the listed run: no level, knobs in order.
                    let isOnly = rowPairs.count == 1
                    var observation = isOnly ? occupiedSendSlot(ordinal: observations.count, knob: knob, runtime: runtime)
                        : SendSlotObservation(ordinal: observations.count, state: .occupiedUnknownDestination)
                    observation.bypassed = observedSendBypass(group: visit.element, control: bypassControl, runtime: runtime)
                    observation.destinationDisplay = observedSendDisplay(group: visit.element, control: bypassControl, sourcePath: sourcePath(at: index), originalParent: originalParent, runtime: runtime)
                    retainMenuControl(at: index, ordinal: observations.count, bypass: bypassControl, level: isOnly ? knob : nil)
                    if !isOnly {
                        displacedOrdinals.append(observations.count)
                        displacedKnobs.append(knob)
                    }
                    observations.append(observation)
                } else if role == (kAXButtonRole as String) {
                    guard let kind = slots.kind(visit.element, runtime: runtime) else { return nil }
                    guard kind == .send else { continue }
                    guard claim([visit.element]) else { return nil }
                    if observingEmptySlot != nil {
                        guard let path = sourcePath(at: index) else { return nil }
                        emptyControls.append(.init(control: visit.element, sourcePath: path))
                    }
                    observations.append(SendSlotObservation(ordinal: observations.count, state: .observedEmpty))
                }
                continue
            }
            if role == (kAXGroupRole as String) {
                if consumedGroups.contains(index) { continue }
                guard let sibling = nextSibling(of: index, in: walk) else { continue }
                guard case let .success(siblingRole) = slotDecidingString(
                    walk[sibling].element, kAXRoleAttribute as String, runtime: runtime
                ) else { return nil }
                if siblingRole == (kAXGroupRole as String) {
                    var groups = [index, sibling]
                    var following = nextSibling(of: sibling, in: walk)
                    while let candidate = following {
                        guard case let .success(candidateRole) = slotDecidingString(
                            walk[candidate].element, kAXRoleAttribute as String, runtime: runtime
                        ) else { return nil }
                        guard candidateRole == (kAXGroupRole as String) else { break }
                        groups.append(candidate)
                        following = nextSibling(of: candidate, in: walk)
                    }
                    // The observed cluster follows an empty send button. Similar automation or
                    // plug-in groups alone do not establish a send, and labels are not identity.
                    guard let hasSendAnchor = sendAnchor(before: index) else { return nil }
                    var groupShapes: [Bool] = []
                    var bypassControls: [AXUIElement] = []
                    for group in groups {
                        guard let shape = assignedSendGroupShape(walk[group].element, runtime: runtime,
                            observingBypass: { bypassControls.append($0) }) else { return nil }
                        groupShapes.append(shape)
                    }
                    guard let firstKnob = following else {
                        if hasSendAnchor && groupShapes.contains(true) { return nil }
                        continue
                    }
                    guard let isKnob = isSendLevelKnob(walk[firstKnob].element, slots: slots, runtime: runtime) else { return nil }
                    guard isKnob else {
                        if hasSendAnchor && groupShapes.contains(true) { return nil }
                        continue
                    }
                    guard hasSendAnchor else { return nil }
                    guard groupShapes.allSatisfy({ $0 }) else { return nil }
                    var knobs = [firstKnob]
                    var next = nextSibling(of: firstKnob, in: walk)
                    while let candidate = next {
                        guard let isKnob = isSendLevelKnob(walk[candidate].element, slots: slots, runtime: runtime) else { return nil }
                        guard isKnob else { break }
                        knobs.append(candidate)
                        next = nextSibling(of: candidate, in: walk)
                    }
                    guard groups.count == knobs.count else { return nil }
                    let controls = (groups + knobs).map { walk[$0].element } + bypassControls
                    guard claim(controls) else { return nil }
                    // A depth-bounded unseen descendant cannot prove this is the complete run.
                    for leaf in walk where leaf.depth == 4 {
                        guard let children = childrenIfRead(leaf.element, runtime: runtime), children.isEmpty else { return nil }
                    }
                    // The run's levels are deliberately not attributed to a group; the knobs are published so a
                    // caller can compare them in order instead of reading their absence as a failed read.
                    clusters.append(((observations.count ..< observations.count + groups.count).map { $0 },
                                     knobs.map { walk[$0].element }))
                    for (offset, group) in groups.enumerated() {
                        consumedGroups.insert(group)
                        let originalParent: AXUIElement? = AXHelpers.getAttribute(walk[group].element, kAXParentAttribute as String, runtime: runtime)
                        retainMenuControl(at: group, ordinal: observations.count, bypass: bypassControls[offset])
                        observations.append(SendSlotObservation(
                            ordinal: observations.count, state: .occupiedUnknownDestination,
                            bypassed: observedSendBypass(group: walk[group].element, control: bypassControls[offset], runtime: runtime),
                            destinationDisplay: observedSendDisplay(group: walk[group].element, control: bypassControls[offset], sourcePath: sourcePath(at: group), originalParent: originalParent, runtime: runtime)
                        ))
                    }
                    continue
                }
                guard let isKnob = isSendLevelKnob(walk[sibling].element, slots: slots, runtime: runtime) else { return nil }
                if isKnob {
                    var bypassControl: AXUIElement?
                    if sendAnchor(before: index) == true {
                        _ = assignedSendGroupShape(visit.element, runtime: runtime, observingBypass: { bypassControl = $0 })
                    }
                    guard claim([visit.element, walk[sibling].element] + (bypassControl.map { [$0] } ?? [])) else { return nil }
                    let originalParent: AXUIElement? = AXHelpers.getAttribute(visit.element, kAXParentAttribute as String, runtime: runtime)
                    var observation = occupiedSendSlot(ordinal: observations.count, knob: walk[sibling].element, runtime: runtime)
                    observation.bypassed = bypassControl.flatMap { observedSendBypass(group: visit.element, control: $0, runtime: runtime) }
                    observation.destinationDisplay = bypassControl.flatMap { observedSendDisplay(group: visit.element, control: $0, sourcePath: sourcePath(at: index), originalParent: originalParent, runtime: runtime) }
                    if let bypassControl { retainMenuControl(at: index, ordinal: observations.count, bypass: bypassControl, level: walk[sibling].element) }
                    observations.append(observation)
                }
                continue
            }
            guard role == (kAXButtonRole as String) else { continue }
            guard let kind = slots.kind(visit.element, runtime: runtime) else { return nil }
            guard kind == .send else { continue }
            let successor = index + 1 < walk.count ? walk[index + 1].element : nil
            let observation = sendSlotObservation(ordinal: observations.count, following: successor, slots: slots, runtime: runtime)
            // The empty anchor is its own observation; a later group run claims only its
            // groups/knobs. All occupied shapes share this one physical-control custody.
            var controls = [visit.element]
            if observation.state == .occupiedUnknownDestination {
                guard let successor else { return nil }
                controls.append(successor)
            }
            guard claim(controls) else { return nil }
            if observation.state == .observedEmpty, observingEmptySlot != nil {
                guard let path = sourcePath(at: index) else { return nil }
                emptyControls.append(.init(control: visit.element, sourcePath: path))
            }
            observations.append(observation)
        }
        if !displacedOrdinals.isEmpty { clusters.append((displacedOrdinals, displacedKnobs)) }
        // No partial walk may publish an ordinal/control selection to an acquisition caller.
        assignedControls.forEach { observingAssignedGroup?($0) }
        emptyControls.forEach { observingEmptySlot?($0) }
        clusters.forEach { observingClusteredKnobs?($0.ordinals, $0.knobs) }
        return observations
    }

    private enum SendLayout {
        /// Every knob follows its own group, group run or button: the list order alone pairs them.
        case listed
        /// It does not. Walk index of each send group and of the knob drawn on its row.
        case displaced([Int: Int])
        case unread
    }

    /// Whether the strip's child list still says which knob belongs to which Send.
    ///
    /// Measured 2026-12-28 on Logic 13.0 (7801): Logic does not reorder the list when a Send is removed or
    /// created again. An empty button can then stand between two groups, with the knobs together behind the last
    /// one: `button, Bus 3, button, Bus 1, knob of Bus 3, knob of Bus 1`. A new knob can also become the strip's
    /// first child. There the element after a group is another Send's knob, or none.
    ///
    /// On screen a knob always touches its own group, inside the group's height, and rows do not overlap. It stands on
    /// the right after a post-fader Send and on the left after a pre-fader one (Logic 13.0, measured 2026-12-29).
    /// So a displaced list is paired by row. Every knob needs one group and every group one knob; an unread frame,
    /// a moving row or a group without a knob leaves the strip unknown.
    private static func sendLayout(
        of walk: [(element: AXUIElement, depth: Int)], slots: StripSlots, runtime: AXHelpers.Runtime
    ) -> SendLayout {
        enum Kind { case group, button, knob, slider, other }
        let rows = walk.indices.filter { walk[$0].depth == 1 }
        var kinds: [Kind] = []
        var hasUnreadSlider = false
        for index in rows {
            guard case let .success(role) = slotDecidingString(walk[index].element, kAXRoleAttribute as String, runtime: runtime)
            else { return .unread }
            switch role {
            case kAXGroupRole as String: kinds.append(.group)
            case kAXButtonRole as String:
                guard let kind = slots.kind(walk[index].element, runtime: runtime) else { return .unread }
                kinds.append(kind == .send ? .button : .other)
            case kAXSliderRole as String:
                // Reading a slider's help can move the focus (volume, pan). Only a slider in a place where the
                // listed order expects a knob is asked here, as before; the others wait until the list is displaced.
                let knobs = kinds.reversed().prefix { $0 == .knob }.count
                let groups = kinds.dropLast(knobs).reversed().prefix { $0 == .group }.count
                guard groups > knobs || kinds.last == .button else { kinds.append(.slider); continue }
                let kind = slots.kind(walk[index].element, runtime: runtime)
                if kind == nil { hasUnreadSlider = true }
                kinds.append(kind == .sendLevel ? .knob : .other)
            default: kinds.append(.other)
            }
        }
        func run(_ kind: Kind, from start: Int) -> Int {
            var end = start
            while end < kinds.count, kinds[end] == kind { end += 1 }
            return end - start
        }
        func isSendGroup(_ row: Int) -> Bool? { assignedSendGroupShape(walk[rows[row]].element, runtime: runtime) }

        // A legacy button can own the next knob. In a list like button, button, knob, group,
        // that would leave the last Send without one. Check the whole Send run before claiming it.
        let buttonKnobs = kinds.indices.filter { $0 > 0 && kinds[$0] == .knob && kinds[$0 - 1] == .button }
        let firstButton = kinds.firstIndex(of: .button) ?? kinds.count
        var isListed = true
        var row = 0
        while row < kinds.count {
            switch kinds[row] {
            case .group:
                let groups = run(.group, from: row), knobs = run(.knob, from: row + groups)
                if knobs > 0 {
                    if knobs != groups { isListed = false }
                    // In an interleaved run the second group has no button anchor for its menu.
                    if row >= 2, row > firstButton, kinds[row - 1] == .knob, kinds[row - 2] == .group {
                        isListed = false
                    }
                } else if !buttonKnobs.isEmpty {
                    for candidate in row..<(row + groups) {
                        guard let isSend = isSendGroup(candidate) else { return .unread }
                        guard isSend else { continue }
                        // Automation before the Send buttons has the same children. Only a knob
                        // on that group's row identifies a displaced Send there.
                        if candidate > firstButton { isListed = false; break }
                        guard let group = frame(of: walk[rows[candidate]].element, runtime: runtime) else { return .unread }
                        for index in buttonKnobs {
                            guard let knob = frame(of: walk[rows[index]].element, runtime: runtime) else { return .unread }
                            if isKnobPlace(knob, of: group) { isListed = false; break }
                        }
                    }
                } else if row > 0, kinds[row - 1] == .button {
                    guard let isSend = isSendGroup(row) else { return .unread }
                    if isSend { isListed = false }
                }
                row += groups + knobs
            case .knob:
                let knobs = run(.knob, from: row)
                if knobs != 1 || row == 0 || kinds[row - 1] != .button { isListed = false }
                row += knobs
            default: row += 1
            }
        }
        if isListed { return .listed }
        guard !hasUnreadSlider else { return .unread }

        var groups: [(index: Int, frame: CGRect)] = []
        var hasUnframedGroup = false
        for row in kinds.indices where kinds[row] == .group {
            guard let isSend = isSendGroup(row) else { return .unread }
            guard isSend else { continue }
            if let frame = frame(of: walk[rows[row]].element, runtime: runtime) { groups.append((rows[row], frame)) }
            else { hasUnframedGroup = true }
        }
        var knobs: [(index: Int, frame: CGRect?)] = []
        for row in kinds.indices where kinds[row] == .knob || kinds[row] == .slider {
            let element = walk[rows[row]].element, knob = frame(of: element, runtime: runtime)
            if kinds[row] == .slider {
                // Away from every Send row it is the volume or the pan.
                if let knob, !hasUnframedGroup, !groups.contains(where: { isKnobPlace(knob, of: $0.frame) }) { continue }
                guard let kind = slots.kind(element, runtime: runtime) else { return .unread }
                guard kind == .sendLevel else { continue }
            }
            knobs.append((rows[row], knob))
        }
        // Without a knob no neighbour's knob can be read. The list decides as before.
        if knobs.isEmpty { return .listed }
        guard !hasUnframedGroup else { return .unread }
        var pairs: [Int: Int] = [:]
        for knob in knobs {
            guard let place = knob.frame else { return .unread }
            let own = groups.filter { isKnobPlace(place, of: $0.frame) }
            guard own.count == 1, pairs[own[0].index] == nil else { return .unread }
            pairs[own[0].index] = knob.index
        }
        guard let column = groups.first(where: { pairs[$0.index] != nil })?.frame else { return .unread }
        for group in groups {
            // The automation row has the same children but is wider. A group as wide as a Send in that column is a
            // Send, also when it is shifted by its knob: pre-fader the knob stands before it.
            let isInColumn = abs(group.frame.width - column.width) <= 2
                && group.frame.minX < column.maxX && column.minX < group.frame.maxX
            guard pairs[group.index] != nil || !isInColumn,
                  frame(of: walk[group.index].element, runtime: runtime) == group.frame else { return .unread }
        }
        return .displaced(pairs)
    }

    private static func isKnobPlace(_ knob: CGRect, of group: CGRect) -> Bool {
        // Post-fader the knob is on the right of its group, pre-fader on the left.
        (abs(knob.minX - group.maxX) <= 2 || abs(group.minX - knob.maxX) <= 2)
            && knob.minY >= group.minY && knob.maxY <= group.maxY
    }

    /// The knobs of a strip with several Sends, by the ordinal of their Send. The list keeps those knobs apart from
    /// the Sends, so the row on screen decides. Nil unless every Send has one knob and every knob one Send.
    static func sendKnobsByRow(ordinals: [Int], knobs: [AXUIElement], controls: [AssignedSendMenuControl],
                               runtime: AXHelpers.Runtime) -> [Int: AXUIElement]? {
        let sends = controls.filter { ordinals.contains($0.ordinal) }
        let rows = sends.compactMap { frame(of: $0.group, runtime: runtime) }
        guard sends.count == ordinals.count, rows.count == sends.count, knobs.count == sends.count else { return nil }
        var owned: [Int: AXUIElement] = [:]
        for knob in knobs {
            guard let place = frame(of: knob, runtime: runtime) else { return nil }
            let own = rows.indices.filter { isKnobPlace(place, of: rows[$0]) }
            guard own.count == 1, owned[sends[own[0]].ordinal] == nil else { return nil }
            owned[sends[own[0]].ordinal] = knob
        }
        // A strip that was moving while it was read proves nothing.
        guard zip(sends, rows).allSatisfy({ frame(of: $0.group, runtime: runtime) == $1 }) else { return nil }
        return owned
    }

    /// The census with the level of every Send. `slots` of a strip with several Sends otherwise carry none.
    static func sendLevelCensus(in strip: AXUIElement, runtime: AXHelpers.Runtime)
        -> (slots: [SendSlotObservation], controls: [AssignedSendMenuControl], knobs: [Int: AXUIElement])? {
        var controls: [AssignedSendMenuControl] = [], clusters: [(ordinals: [Int], knobs: [AXUIElement])] = []
        guard var slots = sendSlotObservations(in: strip, runtime: runtime, observingAssignedGroup: { controls.append($0) },
            observingClusteredKnobs: { clusters.append(($0, $1)) }) else { return nil }
        var knobs: [Int: AXUIElement] = [:]
        for control in controls { knobs[control.ordinal] = control.level }
        for cluster in clusters {
            guard let rows = sendKnobsByRow(ordinals: cluster.ordinals, knobs: cluster.knobs, controls: controls,
                                            runtime: runtime) else { continue }
            for (ordinal, knob) in rows where slots.indices.contains(ordinal) {
                let read = occupiedSendSlot(ordinal: ordinal, knob: knob, runtime: runtime)
                slots[ordinal].levelRaw = read.levelRaw
                slots[ordinal].levelDescription = read.levelDescription
                knobs[ordinal] = knob
            }
        }
        return (slots, controls, knobs)
    }

    private static func frame(of element: AXUIElement, runtime: AXHelpers.Runtime) -> CGRect? {
        guard let origin = AXHelpers.getPosition(element, runtime: runtime),
              let size = AXHelpers.getSize(element, runtime: runtime), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// A capability shape, not a destination discriminator. Automation may share this shape;
    /// only the surrounding qualified send-button/group/knob run authorizes occupancy.
    static func assignedSendGroupShape(
        _ group: AXUIElement, runtime: AXHelpers.Runtime, observingBypass: ((AXUIElement) -> Void)? = nil
    ) -> Bool? {
        guard let children = childrenIfRead(group, runtime: runtime) else { return nil }
        guard children.count == 2 else { return false }
        guard case let .success(firstRole) = slotDecidingString(children[0], kAXRoleAttribute as String, runtime: runtime),
              case let .success(secondRole) = slotDecidingString(children[1], kAXRoleAttribute as String, runtime: runtime)
        else { return nil }
        let matches = firstRole == (kAXCheckBoxRole as String) && secondRole == (kAXButtonRole as String)
        if matches { observingBypass?(children[0]) }
        return matches
    }

    /// Read display only after occupancy qualified this group. Recheck the retained parent
    /// source ancestry and own control around the read; never adopt a migrated group.
    /// Missing, malformed or unread display loses only this optional value, not occupancy.
    private static func observedSendDisplay(group: AXUIElement, control: AXUIElement, sourcePath: [AXUIElement]?, originalParent: AXUIElement?, runtime: AXHelpers.Runtime) -> String? {
        guard let sourcePath, sourcePath.count >= 2, CFEqual(sourcePath[0], group), let originalParent else { return nil }
        func stillInSource() -> Bool {
            for (child, parent) in zip(sourcePath, sourcePath.dropFirst()) {
                guard let peers = childrenIfRead(parent, runtime: runtime),
                      peers.filter({ CFEqual($0, child) }).count == 1 else { return false }
            }
            // Logic's assigned group has an off-walk AXParent proxy, not the source strip.
            // Hold it before level/bypass reads only as another stability witness. The original
            // source's child-list ancestry above remains mandatory; the proxy cannot replace it.
            guard let currentParent: AXUIElement = AXHelpers.getAttribute(group, kAXParentAttribute as String, runtime: runtime),
                  CFEqual(originalParent, currentParent),
                  let proxyChildren = childrenIfRead(originalParent, runtime: runtime),
                  proxyChildren.filter({ CFEqual($0, group) }).count == 1 else { return false }
            return true
        }
        guard stillInSource(),
              case .success(.some(let text)) = slotDecidingString(group, kAXDescriptionAttribute as String, runtime: runtime),
              !text.isEmpty,
              AXHelpers.getRole(group, runtime: runtime) == kAXGroupRole as String else { return nil }
        var currentControl: AXUIElement?
        guard assignedSendGroupShape(group, runtime: runtime, observingBypass: { currentControl = $0 }) == true,
              currentControl.map({ CFEqual($0, control) }) == true,
              stillInSource() else { return nil }
        return text
    }

    /// Consume the retained direct child's value, then corroborate that same control.
    /// Neither a new checkbox nor a nonbinary/unread value becomes a bypass default.
    static func observedSendBypass(group: AXUIElement, control: AXUIElement, runtime: AXHelpers.Runtime) -> Bool? {
        guard case .success(.some(let value)) = AXHelpers.getAttributeResult(
            control, kAXValueAttribute as String, runtime: runtime) as Result<NSNumber?, AXHelpers.AXStatusError>,
              value.doubleValue == 0 || value.doubleValue == 1,
              let children = childrenIfRead(group, runtime: runtime), children.count == 2,
              CFEqual(children[0], control),
              case .success(.some(let role)) = AXHelpers.getAttributeResult(
                control, kAXRoleAttribute as String, runtime: runtime) as Result<String?, AXHelpers.AXStatusError>,
              role == kAXCheckBoxRole as String,
              case .success(.some(let listRole)) = AXHelpers.getAttributeResult(
                children[1], kAXRoleAttribute as String, runtime: runtime) as Result<String?, AXHelpers.AXStatusError>,
              listRole == kAXButtonRole as String else { return nil }
        // Offscreen native controls can expose the generic assigned-slot placeholder
        // with a default checkbox value. Occupancy stays known; signal bypass does not.
        if case .success(.some(let description)) = slotDecidingString(group, kAXDescriptionAttribute as String, runtime: runtime),
           AXLocalePolicy.sendButtonPlaceholder.matches(description) { return nil }
        // The display read can itself observe a change. Preserve the same value
        // and original direct controls after that deciding read, not a stale bit.
        guard case .success(.some(let current)) = AXHelpers.getAttributeResult(
            control, kAXValueAttribute as String, runtime: runtime) as Result<NSNumber?, AXHelpers.AXStatusError>,
              current.doubleValue == value.doubleValue,
              case .success(.some(let finalRole)) = AXHelpers.getAttributeResult(
                control, kAXRoleAttribute as String, runtime: runtime) as Result<String?, AXHelpers.AXStatusError>,
              finalRole == kAXCheckBoxRole as String,
              case .success(.some(let finalListRole)) = AXHelpers.getAttributeResult(
                children[1], kAXRoleAttribute as String, runtime: runtime) as Result<String?, AXHelpers.AXStatusError>,
              finalListRole == kAXButtonRole as String,
              let finalChildren = childrenIfRead(group, runtime: runtime), finalChildren.count == 2,
              zip(finalChildren, children).allSatisfy({ CFEqual($0, $1) }) else { return nil }
        return value.doubleValue == 1
    }

    /// The index of the element after `index` at the same depth with nothing shallower between —
    /// its next sibling in the walk — or `nil` when it is the last of its parent's children.
    private static func nextSibling(of index: Int, in walk: [(element: AXUIElement, depth: Int)]) -> Int? {
        let depth = walk[index].depth
        var cursor = index + 1
        while cursor < walk.count, walk[cursor].depth > depth { cursor += 1 }
        return cursor < walk.count && walk[cursor].depth == depth ? cursor : nil
    }

    /// Whether `element` is the send level knob, or `nil` when its role or help did not read: a
    /// slider that will not say what it is may be the knob of an assigned send. A role or help it
    /// does not have is an answer — not a knob.
    private static func isSendLevelKnob(_ element: AXUIElement, slots: StripSlots, runtime: AXHelpers.Runtime) -> Bool? {
        guard case let .success(role) = slotDecidingString(element, kAXRoleAttribute as String, runtime: runtime) else {
            return nil
        }
        guard role == (kAXSliderRole as String) else { return false }
        return slots.kind(element, runtime: runtime).map { $0 == .sendLevel }
    }

    /// A string that decides whether an element is part of a routing slot, with the two
    /// statuses that are answers (`isDefinitiveAbsence`) read as "has none", so `.failure` is only
    /// ever an unread or malformed value, never a silently omitted possible competitor.
    static func slotDecidingString(
        _ element: AXUIElement,
        _ attribute: String,
        runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        let read: Result<AnyObject?, AXHelpers.AXStatusError> =
            AXHelpers.getAttributeResult(element, attribute, runtime: runtime)
        if case let .failure(error) = read, error.isDefinitiveAbsence { return .success(nil) }
        return read.flatMap { value in
            guard let value else { return .success(nil) }
            guard CFGetTypeID(value) == CFStringGetTypeID(), let string = value as? String else {
                return .failure(.malformedAttribute)
            }
            return .success(string)
        }
    }

    /// One slot's reading from the element that follows its button, if any.
    private static func sendSlotObservation(
        ordinal: Int,
        following successor: AXUIElement?,
        slots: StripSlots,
        runtime: AXHelpers.Runtime
    ) -> SendSlotObservation {
        guard let successor else {
            return SendSlotObservation(ordinal: ordinal, state: .observedEmpty)
        }
        let role = slotDecidingString(successor, kAXRoleAttribute as String, runtime: runtime)
        switch role {
        case let .failure(error) where !error.isDefinitiveAbsence:
            return SendSlotObservation(ordinal: ordinal, state: .unreadable)
        case .failure:
            return SendSlotObservation(ordinal: ordinal, state: .observedEmpty)
        case let .success(value):
            guard value == (kAXSliderRole as String) else {
                return SendSlotObservation(ordinal: ordinal, state: .observedEmpty)
            }
        }
        guard let kind = slots.kind(successor, runtime: runtime) else {
            return SendSlotObservation(ordinal: ordinal, state: .unreadable)
        }
        guard kind == .sendLevel else { return SendSlotObservation(ordinal: ordinal, state: .observedEmpty) }
        return occupiedSendSlot(ordinal: ordinal, knob: successor, runtime: runtime)
    }

    /// An occupied slot, with the level carried when it can be. A failed, non-numeric or
    /// non-finite read of the level changes nothing about the occupancy.
    /// A raw level is a CFNumber that is finite. NSNumber bridges CFBoolean, so the CF type is checked: a boolean, a
    /// string or anything else is "unread", never 0 or 1. (`set_send_level_verified` reads its knob the same way.)
    static func finiteCFNumber(_ value: AnyObject?) -> Double? {
        guard let value, CFGetTypeID(value) == CFNumberGetTypeID(),
              let number = value as? NSNumber, number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    static func occupiedSendSlot(
        ordinal: Int,
        knob: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> SendSlotObservation {
        var levelRaw: Double?
        let value: Result<AnyObject?, AXHelpers.AXStatusError> =
            AXHelpers.getAttributeResult(knob, kAXValueAttribute as String, runtime: runtime)
        if case let .success(raw) = value { levelRaw = finiteCFNumber(raw) }
        var levelDescription: String?
        let description: Result<String?, AXHelpers.AXStatusError> =
            AXHelpers.getAttributeResult(knob, kAXValueDescriptionAttribute as String, runtime: runtime)
        if case let .success(text) = description, let text, !text.isEmpty {
            levelDescription = text
        }
        return SendSlotObservation(
            ordinal: ordinal,
            state: .occupiedUnknownDestination,
            levelRaw: levelRaw,
            levelDescription: levelDescription
        )
    }

    /// Every descendant of `element` to `maxDepth`, in the order `AXHelpers.findAllDescendants`
    /// visits them and each with its depth below `element` (children are depth 1), or `nil` when a
    /// children read at any level failed with a status that is not an answer. Input, output and
    /// send readers share this walk rather than flattening a failed read into "no children". The depth is what
    /// lets a group be paired with its next SIBLING rather than with its own last descendant.
    static func preOrderDescendants(
        of element: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime,
        depth: Int = 1
    ) -> [(element: AXUIElement, depth: Int)]? {
        guard maxDepth > 0 else { return [] }
        guard let children = childrenIfRead(element, runtime: runtime) else { return nil }
        var visited: [(element: AXUIElement, depth: Int)] = []
        for child in children {
            visited.append((child, depth))
            guard let below = preOrderDescendants(
                of: child, maxDepth: maxDepth - 1, runtime: runtime, depth: depth + 1
            ) else {
                return nil
            }
            visited.append(contentsOf: below)
        }
        return visited
    }

    /// Leading Help sentences, or the input/MIDI tokens of a measured help-free strip. Nil when the
    /// child list could not be read (#766).
    ///
    /// `nil` and `[]` are kept apart on purpose. A strip nobody could read otherwise reports no
    /// slots, and every clause phrased as an ABSENCE — "no output slot", "no audio effect slot" —
    /// then passes over it and classifies it confidently. The census this was derived from gained
    /// the same distinction from a review on 2026-09-08 for exactly that reason.
    ///
    /// Direct children only, because that is where the measurement was taken: the slots sit on the
    /// strip itself, and descending further would pull in the inserted plug-ins' own controls.
    static func slotKinds(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> [String]? {
        guard case let .success(children) = AXHelpers.childrenResult(strip, runtime: runtime) else {
            return nil
        }
        guard let slots = StripSlots(children, runtime: runtime, requireAllHelp: true) else { return nil }
        if let positions = slots.positions {
            if slots.externalMIDI { return [AXLocalePolicy.assignControlHelpKeyword.canonical] }
            // The settling reader compares the same policy tokens in either mode.
            return positions.compactMap {
                switch $0 {
                case .input: return AXLocalePolicy.inputSlotHelpKeyword.canonical
                case .midiEffect: return AXLocalePolicy.midiEffectSlotHelpKeyword.canonical
                default: return nil
                }
            }
        }
        guard !slots.helps.contains(.notAsked) else { return nil }
        return slots.helps.compactMap { sample in
            guard case .read(let text?) = sample, let dot = text.firstIndex(of: ".") else { return nil }
            return text[..<dot].lowercased()
        }
    }

    /// What the SELECTED track's inspector channel strip says the track is (#766).
    ///
    /// Measured 2026-09-09 on Logic 12.3 (6674), en, on tracks created by each `create_*`:
    ///
    ///     Input slot                                    audio
    ///     MIDI Effect slot                              software instrument OR DRUMMER
    ///     no output slot + an Assign control row        external MIDI
    ///
    /// The middle row is why this returns a THREE-valued reading rather than a `TrackType`: a drummer track's
    /// strip is identical to a software instrument's, so the honest answer for that shape is no
    /// answer, and the caller keeps whatever the header said. Returning `.softwareInstrument` there
    /// would be a confident wrong answer on every drummer track.
    ///
    /// External MIDI is the one claim here resting on an ABSENCE, so it is made only from a child
    /// list that was actually read: `slotKinds` returns `nil` rather than `[]` when it was not, and
    /// this refuses on `nil` instead of reading it as "no output slot".
    static func inspectorStripReading(
        expectedName: String,
        settleAttempts: Int = 20,
        settleInterval: useconds_t = 50_000,
        runtime: Runtime = .production
    ) -> StripReading {
        guard let window = mainWindow(runtime: runtime),
              let strip = inspectorChannelStrip(named: expectedName, in: window, runtime: runtime.ax)
        else { return .undetermined }

        // TWICE, and they must agree. The strip's NAME can arrive before its SLOTS do — measured
        // 2026-09-08 and written into `Scripts/observations/reverify-inspector-strip-type-slots.sh`:
        // the first run after a rebuild put a `Studio Grand` strip in `neither` and the three runs
        // after it agreed. So settling on the name does NOT close the rebuild race, and a rule read
        // once off a surface that is still catching up is a reading of the transition rather than of
        // the state. Found by review 2026-09-09, which cited this project's own note back at it.
        let value = settledReading(attempts: settleAttempts, interval: settleInterval) {
            slotKinds(in: strip, runtime: runtime.ax)
        }
        // The strip must STILL be the one we acquired. Two equal readings prove the slots stopped
        // moving; they do not prove the strip did not become a different track's midway. Re-reading
        // the name afterwards closes that, and it is the part of the freshness question that CAN be
        // closed cheaply.
        //
        // What it does NOT close, stated because a review asked for it and the answer is a residual
        // rather than a fix: two consecutive PRE-rebuild readings also agree, so a strip whose name
        // has already changed while its slots have not yet been rebuilt settles on the old slots.
        // Requiring an observed TRANSITION instead would refuse the ordinary case, where the strip
        // is already correct when it is acquired and never changes. Bounding staleness therefore
        // rests on the create path's own settling in front of this, and the honest description of
        // this rule is "the slots stopped moving and the strip is still the same one", not "the
        // slots are fresh".
        guard AXPluginInstanceIdentity.nameForComparison(strip, runtime: runtime.ax) == expectedName else {
            return .undetermined
        }
        return value
    }

    /// Descriptions of the buttons of the selected track's inspector strip, read once; nil when the strip is not
    /// there. The strip's Setting button is described with the patch or setting the strip was loaded with.
    static func inspectorStripButtons(expectedName: String, runtime: Runtime = .production) -> [String]? {
        guard let window = mainWindow(runtime: runtime),
              let strip = soleInspectorStrip(named: expectedName, in: window, runtime: runtime.ax) else { return nil }
        return AXHelpers.getChildren(strip, runtime: runtime.ax)
            .filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXButtonRole as String }
            .compactMap { AXHelpers.getDescription($0, runtime: runtime.ax) }
    }

    /// Reads slot kinds until two consecutive readings AGREE, then classifies.
    ///
    /// Split from the live lookup so the stability rule can be driven directly: a test that has to
    /// stand up a whole window cannot easily make the slots change between reads, and a rule nothing
    /// exercises is a rule nothing checks. Measured by mutation — collapsing this to a single read
    /// left the rest of the suite green.
    static func settledReading(
        attempts: Int,
        interval: useconds_t,
        read: () -> [String]?
    ) -> StripReading {
        var previous: [String]?
        for attempt in 0..<max(1, attempts) {
            let current = read()
            // An unreadable child list is not a state to settle on: it is refused outright rather
            // than compared against the next read, which could agree with it for the wrong reason.
            guard current != nil else { return .undetermined }
            if let previous, previous == current { return reading(fromSlotKinds: current) }
            previous = current
            if attempt + 1 < max(1, attempts) { usleep(interval) }
        }
        return .undetermined
    }

    /// What a strip's slots amount to (#766).
    ///
    /// `instrumentFamily` is a THIRD answer rather than a second spelling of `undetermined`,
    /// because the two are different facts and the create path publishes them differently: one
    /// says the strip was read and its answer is a family this read cannot narrow, the other says
    /// no strip answered. Collapsing them would also make the MIDI-effect branch unobservable —
    /// it would return the same thing as falling through, and a rule nothing can distinguish is
    /// not a rule.
    enum StripReading: Equatable {
        case type(TrackType)
        case instrumentFamily
        case undetermined
    }

    /// The classification itself, separated from reading it off a live strip so it can be tested
    /// against the shapes that were measured rather than only against a running Logic (#766).
    ///
    /// `nil` in means the child list was unreadable and `nil` out is the only correct answer: the
    /// external-MIDI clause is phrased as an absence, and a strip nobody could read shows no output
    /// slot either.
    static func reading(fromSlotKinds kinds: [String]?) -> StripReading {
        guard let kinds else { return .undetermined }
        let has = { (set: AXLocalePolicy.LabelSet) in kinds.contains { set.containsAny(in: $0) } }

        // The three signals are COUNTED, not tried in order. Ordering them made source position
        // decide every shape the census did not sample: the sampled strips are disjoint, so
        // swapping the first two branches left every fixture green while changing the answer for
        // any strip carrying both. That is the same defect as the header classifier's
        // first-match-wins, which is what #766 is about. Found by review 2026-09-09.
        let inputSlot = has(AXLocalePolicy.inputSlotHelpKeyword)
        let midiEffectSlot = has(AXLocalePolicy.midiEffectSlotHelpKeyword)
        // External MIDI rests on ABSENCES, and one unreadable label must not be able to fake them.
        // A review traced it: a strip with a readable `Assign control` child and an output slot
        // whose help answers `noValue` yields `["assign control"]`, and a rule of "assign control
        // and no output slot" then answers external MIDI for an ordinary strip.
        //
        // So the audio path must be absent in THREE places at once. Measured 2026-09-09: the
        // external-MIDI strip (`Off 1`) has no output slot, no send slot and no audio effect slot,
        // and carries four `Assign control` rows; every other strip in that project has all three.
        // One unreadable label cannot produce that shape — three would have to fail together on the
        // one strip that also carries assign controls.
        //
        // It is still an absence rule and still the weakest clause here. The recorded limit on this
        // file (`45d6a4b6`) — an unfound output slot means "not identified", never "routed nowhere"
        // — still applies. This raises the number of coincidences a wrong answer needs; it does not
        // remove the class.
        let externalMIDIShape = has(AXLocalePolicy.assignControlHelpKeyword)
            && !has(AXLocalePolicy.outputSlotHelpKeyword)
            && !has(AXLocalePolicy.sendSlotHelpKeyword)
            && !has(AXLocalePolicy.sendOrIOControlLabel)
            && !has(AXLocalePolicy.audioPluginSlotLabel)

        let signals = [inputSlot, midiEffectSlot, externalMIDIShape].filter { $0 }.count
        guard signals == 1 else { return .undetermined }

        if inputSlot { return .type(.audio) }
        // A drummer strip is identical to a software instrument's, so the family is where this
        // stops. Narrowing here is the confident wrong answer #766's first half removed.
        if midiEffectSlot { return .instrumentFamily }
        return .type(.externalMIDI)
    }

    /// The inspector's channel strip for the SELECTED track, or `nil` (#766).
    ///
    /// The inspector rebuilds this strip when the selection changes, so the caller must say which
    /// track it expects and this refuses until the strip's own name agrees. Without that wait the
    /// read races the rebuild and reports the PREVIOUS track's strip, which looks like a settled
    /// answer. Two tracks with the same name defeat the agreement and that is not detectable here.
    static func inspectorChannelStrip(
        named expected: String,
        in window: AXUIElement,
        settleAttempts: Int = 40,
        settleInterval: useconds_t = 50_000,
        runtime: AXHelpers.Runtime = .production
    ) -> AXUIElement? {
        // The inspector REBUILDS this strip when the selection changes, and the rebuild is not
        // finished when the operation that changed the selection returns. Reading once made the
        // answer a race: the strip still names the previous track, the name does not agree, and the
        // read degrades to the header's `unknown` — intermittently, which is worse than never.
        //
        // Bounded, because the other reason the name never agrees is that it never will: a name
        // that was not live-identity-backed, or two tracks sharing one.
        for attempt in 0..<max(1, settleAttempts) {
            if let only = soleInspectorStrip(named: expected, in: window, runtime: runtime) {
                return only
            }
            if attempt + 1 < max(1, settleAttempts) { usleep(settleInterval) }
        }
        return nil
    }

    /// The one inspector strip carrying `expected`, or nil when there is not exactly one.
    ///
    /// Split out of the settle loop so the candidate set is counted at one place instead of once
    /// per attempt — `Scripts/check-ax-locator-census.py` reads the SHAPE of a lookup, and a
    /// count-and-refuse written inside a loop reads to it as a reduction to the first hit.
    ///
    /// EXACTLY ONE, or no answer. Returning the first of several published the OLD track's type
    /// confidently whenever two tracks share a name — the ticket admitted that identity weakness
    /// and the code promoted the ambiguous match anyway. Refusing is the rule the rest of this file
    /// already applies. Found by review 2026-09-09.
    private static func soleInspectorStrip(
        named expected: String,
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        // Retain ancestry from this same walk. A subsequent AXParent lookup
        // could see another tree while Logic rebuilds the Inspector.
        var inList = AXHelpers.ElementIdentitySet()
        let matches = AXHelpers.findAllDescendants(
            of: window, role: kAXLayoutItemRole as String, maxDepth: 8, outsideContentTables: true, runtime: runtime,
            observingRole: { element, role in
                if role == kAXListRole as String { inList.insert(element) }
            },
            observingChildren: { parent, children in
                if inList.contains(parent) {
                    for child in children { inList.insert(child) }
                }
            }
        ).filter { item in
            guard case .success(let help) = slotDecidingString(item, kAXHelpAttribute, runtime: runtime)
            else { return false }
            if let help {
                return AXLocalePolicy.inspectorChannelStripHelpPrefix.hasPrefixAny(help)
                    && AXPluginInstanceIdentity.nameForComparison(item, runtime: runtime) == expected
            }
            // The Inspector Mixer is below an AXList. Its Library indicators
            // move during a rebuild and may be absent. The main Mixer is outside.
            guard inList.contains(item),
                  AXPluginInstanceIdentity.nameForComparison(item, runtime: runtime) == expected,
                  let children = childrenIfRead(item, runtime: runtime),
                  let slots = StripSlots(children, runtime: runtime), let kinds = slots.positions else { return false }
            return kinds.contains(.output) || slots.externalMIDI
        }
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            Log.info("soleInspectorStrip: \(matches.count) strips are named \(expected); "
                + "refusing rather than returning the first in tree order", subsystem: "ax")
        }
        return nil
    }

    /// The sliders among `sliders` that satisfy `volumeFaderSelector`, judged one at a time.
    ///
    /// #290. Shared so a caller that has ALREADY enumerated a subtree judges volume identity over
    /// that same array rather than over a fresh walk of the tree, which can read differently.
    static func volumeFaderCandidates(
        among sliders: [AXUIElement],
        runtime: AXHelpers.Runtime
    ) -> [AXUIElement] {
        sliders.filter { slider in
            let candidate = AXResolvableCandidate.make(from: slider, runtime: runtime)
            return resolve(volumeFaderSelector, in: [candidate], locale: "any") == .exact(index: 0)
        }
    }

    static func findVolumeFader(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production,
        requireUnique: Bool = false,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> AXUIElement? {
        let failures = AXPluginInstanceIdentity.FailedReads()
        let ax = requireUnique ? AXPluginInstanceIdentity.noting(failures, over: runtime) : runtime
        let sliders: [AXUIElement]
        if requireUnique {
            guard let observed = completelyReadSliders(in: strip, runtime: ax) else { return nil }
            sliders = observed
        } else {
            sliders = AXHelpers.findAllDescendants(
                of: strip, role: kAXSliderRole, maxDepth: 4, runtime: ax,
                batchingRoleAndChildren: true,
                observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
                observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) }
            )
        }
        // Second atlas adoption. This site had BOTH of the shapes ADR-007 exists to remove: it
        // returned the first description match when several qualified, and it fell back to
        // `sliders.first` — position 0 — when none did. Routing it through the resolver removes
        // both, because `failClosed` refuses an ambiguous set and there is no positional path to
        // fall into.
        let candidates = volumeFaderCandidates(among: sliders, runtime: ax)
        if requireUnique, failures.any { return nil }
        if candidates.count == 1 { return candidates[0] }
        if candidates.count > 1 {
            Log.info("findVolumeFader: \(candidates.count) sliders satisfy the volume selector; "
                + "refusing rather than returning the first in tree order", subsystem: "ax")
            return nil
        }
        // Measured 2026-08-21 on Logic 12.3, and again through the census since: a strip has two
        // sliders and one of them names itself, so this branch is not reached. It used to return
        // position 0 anyway. A tree that reaches it is one this code has never been measured
        // against, and answering with an index there is the wrong-target behaviour the ADR names.
        if !sliders.isEmpty {
            Log.info("findVolumeFader: no slider among \(sliders.count) satisfies the volume "
                + "selector; refusing rather than falling back to position 0", subsystem: "ax")
        }
        return nil
    }

    /// The atlas selector for a volume fader, on a track header or a mixer strip.
    ///
    /// Evidence is the alias set across the fields Logic might carry the name in, and nothing else.
    ///
    /// `anyAttributeContainsAny`, not two per-attribute predicates: those are ANDed, and naming
    /// both `AXHelp` and `AXDescription` demands the label appear in both. Logic puts a header
    /// fader's name in `AXDescription` and its sentence in `AXHelp`, a synthetic fixture carries
    /// only the description, and the conjunction matched neither reliably — the existing mixer
    /// tests caught that draft.
    ///
    /// A `valueSignature` is deliberately ABSENT. The header fader was measured at `0...233`; the
    /// mixer strip's range was not, and a selector asserting a number nobody read is the failure
    /// this whole sequence has been about. The aliases discriminate on their own — the pan slider
    /// carries none of `volume` / `fader` / `볼륨` in any of these fields — which is what
    /// `sliderText(_:).isVolumeFader` already relied on.
    static let volumeFaderSelector = SemanticSelector(
        id: .trackHeaderVolumeFader,
        requiredRole: kAXSliderRole as String,
        allowedSubroles: [],
        titleAliases: [:],
        ancestorConstraints: [],
        attributePredicates: [
            .attributes([kAXHelpAttribute as String,
                         kAXDescriptionAttribute as String,
                         kAXRoleDescriptionAttribute as String],
                        anyOf: AXLocalePolicy.sliderVolumeHint.labels, mode: .contains),
        ],
        geometryHint: nil,
        minimumConfidence: 0.6,
        ambiguityPolicy: .failClosed
    )

    /// The existing bounded walk, refusing unread roles/children and unseen boundary descendants.
    /// Physical scalar selectors share this enumeration; legacy selectors keep their old walk.
    static func completelyReadSliders(in strip: AXUIElement, runtime: AXHelpers.Runtime) -> [AXUIElement]? {
        guard let walk = preOrderDescendants(of: strip, maxDepth: 4, runtime: runtime) else { return nil }
        var observed: [AXUIElement] = []
        for visit in walk {
            if visit.depth == 4 {
                guard let children = childrenIfRead(visit.element, runtime: runtime), children.isEmpty else { return nil }
            }
            let role: Result<String?, AXHelpers.AXStatusError> =
                AXHelpers.getAttributeResult(visit.element, kAXRoleAttribute as String, runtime: runtime)
            // A missing role is a possible competing slider, not a non-slider.
            guard case .success(.some(let value)) = role, !value.isEmpty else { return nil }
            if value == kAXSliderRole as String { observed.append(visit.element) }
        }
        return observed
    }

    /// #1571: which pan knob a strip carries, from Logic's locale-invariant AX descriptions only.
    ///
    /// Measured on Logic 13.0 (7801) in ko-KR, en-US and de-DE by switching one strip through each
    /// mode: a Pan/Balance knob is an `AXSlider` whose `AXStaticText` child is described
    /// `knob readout` (also present in every one of the ten 2026-11 mixer censuses); a Stereo Pan
    /// knob's child is described `panner readout`; in Binaural mode the slider is gone and the strip
    /// carries an `AXLayoutArea` described `pan`. The slider's own description and help are
    /// localized and are not consulted here. Any failed read answers `unreadable`, never a mode.
    static let panBalanceReadoutDescription = "knob readout"
    static let stereoPanReadoutDescription = "panner readout"
    static let binauralPannerDescription = "pan"

    /// Measured range of both pan knobs (AXMinValue/AXMaxValue), used only to separate two
    /// readout-carrying sliders on one strip.
    static let panKnobRange: (min: Double, max: Double) = (-64, 63)

    /// Finds the panner by its own invariant, independent of the scalar slider pick and of Help.
    /// Walks the strip to depth 4. Every readout-carrying slider must also carry the measured pan
    /// range, so a send knob with a readout is never taken for the panner. `no_control` needs a
    /// complete walk with no panner-like element at all and the scalar census proving no pan
    /// slider; an unclassifiable panner-like element is `unrecognized`; anything unread is
    /// `unreadable`.
    static func panModeObservation(
        strip: AXUIElement, scalarPan: ChannelStripState.ScalarReadback?, runtime: AXHelpers.Runtime
    ) -> PanModeObservation {
        enum Read { case value(String?), failed }
        func string(_ element: AXUIElement, _ attribute: String) -> Read {
            let read: Result<String?, AXHelpers.AXStatusError> =
                AXHelpers.getAttributeResult(element, attribute, runtime: runtime)
            switch read {
            case let .success(value): return .value(value)
            case let .failure(error) where error.isDefinitiveAbsence: return .value(nil)
            case .failure: return .failed
            }
        }
        func number(_ element: AXUIElement, _ attribute: String) -> Double? {
            guard case .success(.some(let value)) = AXHelpers.getAttributeResult(element, attribute, runtime: runtime)
                    as Result<AnyObject?, AXHelpers.AXStatusError>,
                  let n = value as? NSNumber, n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        guard let walk = preOrderDescendants(of: strip, maxDepth: 4, runtime: runtime) else {
            return .init(state: .unreadable)
        }
        var modes: [String] = []
        var unresolved = false, unfamiliar = false
        for visit in walk {
            // Same completeness rule as `completelyReadSliders`: an unseen deeper branch may hold a
            // competing panner.
            if visit.depth == 4 {
                guard let below = childrenIfRead(visit.element, runtime: runtime), below.isEmpty else {
                    return .init(state: .unreadable)
                }
            }
            // An empty role is a possible competing panner, as in `completelyReadSliders`.
            guard case .value(let role?) = string(visit.element, kAXRoleAttribute as String), !role.isEmpty else {
                return .init(state: .unreadable)
            }
            if role == kAXSliderRole as String {
                guard let children = childrenIfRead(visit.element, runtime: runtime) else { unresolved = true; continue }
                var readouts: [Read] = []
                for child in children {
                    guard case .value(let childRole) = string(child, kAXRoleAttribute as String) else {
                        unresolved = true; continue
                    }
                    if childRole == kAXStaticTextRole as String {
                        readouts.append(string(child, kAXDescriptionAttribute as String))
                    }
                }
                guard !readouts.isEmpty else { continue }   // e.g. the volume fader
                guard let low = number(visit.element, kAXMinValueAttribute as String),
                      let high = number(visit.element, kAXMaxValueAttribute as String) else {
                    unresolved = true; continue
                }
                guard low == panKnobRange.min, high == panKnobRange.max else { continue }   // send knob
                for readout in readouts {
                    switch readout {
                    case .failed: unresolved = true
                    case .value(panBalanceReadoutDescription): modes.append(PanModeObservation.panBalance)
                    case .value(stereoPanReadoutDescription): modes.append(PanModeObservation.stereoPan)
                    case .value: unfamiliar = true
                    }
                }
            } else if role == "AXLayoutArea" {
                switch string(visit.element, kAXDescriptionAttribute as String) {
                case .value(binauralPannerDescription?): modes.append(PanModeObservation.binaural)
                case .value(let d?) where !d.isEmpty: unfamiliar = true
                default: unresolved = true
                }
            }
        }
        if unresolved { return .init(state: .unreadable) }
        if modes.count == 1, !unfamiliar { return .init(state: .observed, mode: modes[0]) }
        if !modes.isEmpty || unfamiliar { return .init(state: .unrecognized) }
        switch scalarPan {
        case .noControl?: return .init(state: .noControl)
        case .observed?: return .init(state: .unrecognized)
        case nil: return .init(state: .unreadable)
        }
    }

    static func findPanControl(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production,
        requireUnique: Bool = false
    ) -> AXUIElement? {
        let failures = AXPluginInstanceIdentity.FailedReads()
        let ax = requireUnique ? AXPluginInstanceIdentity.noting(failures, over: runtime) : runtime
        let sliders: [AXUIElement]
        if requireUnique {
            guard let observed = completelyReadSliders(in: strip, runtime: ax) else { return nil }
            sliders = observed
        } else {
            sliders = AXHelpers.findAllDescendants(
                of: strip, role: kAXSliderRole, maxDepth: 4, runtime: ax
            )
        }
        let described = sliders.filter { sliderText($0, runtime: ax).isPanControl }
        if requireUnique {
            guard !failures.any else { return nil }
            if described.count == 1 { return described[0] }
            if described.count > 1 { return nil }
            // Reuse the header selector's existing two-slider/one-named-volume elimination,
            // without assigning physical pan from a slider's position in the strip.
            let volumes = volumeFaderCandidates(among: sliders, runtime: ax)
            guard !failures.any, sliders.count == 2, volumes.count == 1 else { return nil }
            guard let candidate = sliders.first(where: { !CFEqual($0, volumes[0]) }) else { return nil }
            let text = sliderText(candidate, runtime: ax).text
            guard !failures.any, !AXLocalePolicy.sliderSendHint.containsAny(in: text),
                  !AXLocalePolicy.sliderZoomHint.containsAny(in: text) else { return nil }
            return candidate
        }
        if let only = described.first {
            if described.count > 1 {
                Log.info("findPanControl: \(described.count) sliders described as a pan control; "
                    + "returning the first in tree order", subsystem: "ax")
            }
            return only
        }
        // `sliders[1]` — identity from tree order, written as an index. Same measurement as the
        // fader above: not reached on a strip whose pan slider carries a description. Silence here
        // would make "the description matched" and "the second slider happened to be pan"
        // indistinguishable, and only one of those is a fact about this strip.
        if sliders.count > 1 {
            Log.info("findPanControl: no slider described as a pan control among \(sliders.count); "
                + "falling back to position 1", subsystem: "ax")
        }
        return sliders.count > 1 ? sliders[1] : nil
    }

}
