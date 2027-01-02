import ApplicationServices
import Foundation


extension AXLogicProElements {
    // MARK: - Transport

    struct ObservedTransportActivity {
        let controlBar: AXUIElement
        let play: AXUIElement
        let record: AXUIElement
        let isPlaying: Bool
        let isRecording: Bool
    }

    /// Approval evidence uses the existing labelled Control Bar discriminator, not
    /// TransportState's compatibility defaults or the first matching checkbox.
    static func observedTransportActivity(
        in window: AXUIElement, runtime: Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil,
        checking check: () throws -> Void
    ) throws -> ObservedTransportActivity? {
        let permits = { (try? check()) != nil }
        func text(_ element: AXUIElement, _ attribute: String) throws -> String? {
            try check()
            let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(element, attribute, runtime: runtime.ax)
            switch read {
            case .success(let value): return value
            case .failure(let error) where error.isDefinitiveAbsence: return nil
            case .failure: throw AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
            }
        }
        // Completeness covers the whole window, including deeper Arrange/Mixer
        // siblings. Use its viewport census bound; an unvisited subtree still refuses.
        guard case .success(let containers) = completeControlBarCensus(
            of: window,
            matching: controlBarCandidateRoles,
            terminalRoles: [kAXButtonRole as String],
            maxDepth: 32,
            runtime: runtime.ax,
            leafRoles: controlBarCensusLeafRoles,
            permittingRead: permits,
            observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) }
        ) else {
            try check(); return nil
        }
        var labelled: [AXUIElement] = []
        var withControls: [AXUIElement] = []
        var observedControls: [(container: AXUIElement, controls: [AXUIElement])] = []
        do {
            for container in containers.matches {
                guard AXLocalePolicy.controlBarGroupLabel.matches(
                    try text(container, kAXDescriptionAttribute), mode: .exactStrict
                ) else { continue }
                labelled.append(container)
                guard case .success(let census) = completeControlBarCensus(
                    of: container,
                    matching: [kAXCheckBoxRole as String],
                    terminalRoles: [kAXButtonRole as String, kAXCheckBoxRole as String],
                    maxDepth: 4,
                    runtime: runtime.ax,
                    deduplicatingElements: false,
                    permittingRead: permits,
                    observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
                    observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) }
                ) else { try check(); return nil }
                var holdsTransportControl = false
                for control in census.matches {
                    guard try text(control, kAXRoleAttribute) == kAXCheckBoxRole as String else {
                        return nil
                    }
                    let title = try text(control, kAXTitleAttribute)
                    let description = try text(control, kAXDescriptionAttribute)
                    holdsTransportControl = holdsTransportControl
                        || exactTransportControl(title: title, description: description)
                }
                if holdsTransportControl { withControls.append(container) }
                observedControls.append((container, census.matches))
            }
            guard let bar = controlBarCandidate(labelled: labelled, withControls: withControls) else { return nil }
            guard let controls = observedControls.first(where: { CFEqual($0.container, bar) })?
                .controls else { return nil }
            var play: [AXUIElement] = []
            var record: [AXUIElement] = []
            for control in controls {
                let title = try text(control, kAXTitleAttribute)
                let description = try text(control, kAXDescriptionAttribute)
                if AXLocalePolicy.transportPlayControl.matches(title, mode: .exactStrict)
                    || AXLocalePolicy.transportPlayControl.matches(description, mode: .exactStrict) { play.append(control) }
                if AXLocalePolicy.transportRecordControl.matches(title, mode: .exactStrict)
                    || AXLocalePolicy.transportRecordControl.matches(description, mode: .exactStrict) { record.append(control) }
            }
            guard play.count == 1, record.count == 1, !CFEqual(play[0], record[0]) else { return nil }
            func value(_ control: AXUIElement) throws -> Bool? {
                try check()
                let read: Result<NSNumber?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(control, kAXValueAttribute, runtime: runtime.ax)
                guard case .success(.some(let value)) = read, value == 0 || value == 1 else { return nil }
                return value.boolValue
            }
            guard let playing = try value(play[0]), let recording = try value(record[0]) else { return nil }
            try check()
            return .init(controlBar: bar, play: play[0], record: record[0], isPlaying: playing, isRecording: recording)
        } catch is AXHelpers.AXStatusError {
            try check(); return nil
        }
    }

    /// Find the transport bar area (toolbar/group containing play, stop, record, etc.)
    static func getTransportBar(runtime: Runtime = .production) -> AXUIElement? {
        guard let window = mainWindow(runtime: runtime) else { return nil }
        // #1677 review (CB-05): a Control Bar lookup that refused (ambiguous, cut off, unreadable)
        // leaves no legacy container to fall back to, or a write could press an unrelated
        // toolbar's button. Only a completed lookup that found nothing allows the scans below.
        let resolution = controlBarResolution(runtime: runtime)
        if case .refused = resolution { return nil }

        if let toolbar = AXHelpers.findChild(of: window, role: kAXToolbarRole, runtime: runtime.ax) {
            return toolbar
        }
        if let toolbar = AXHelpers.findDescendant(of: window, role: kAXToolbarRole, maxDepth: 6, outsideContentTables: true, runtime: runtime.ax),
           looksLikeTransportContainer(toolbar, runtime: runtime.ax) {
            return toolbar
        }
        if let group = AXHelpers.findDescendant(of: window, role: kAXGroupRole, identifier: "Transport", outsideContentTables: true, runtime: runtime.ax) {
            return group
        }

        // #628: the discriminated sibling accessor, before the keyword scan that guesses.
        //
        // This composition is not new to the codebase — `AccessibilityChannel+Transport.swift:11`
        // already writes `getControlBar() ?? getTransportBar()` at a call site. Folding it in here
        // needs no answer to "is a transport bar a control bar", because `getControlBar` returns an
        // element only when exactly one labelled group holds a checkbox and nil otherwise: when it
        // answers, it has identified something; when it does not, the scan below runs exactly as
        // before.
        //
        // Measured on Logic 12.3 before making the change: `getControlBar()` resolves, and it
        // returns THE SAME element the scan was taking first. So this is observationally a no-op on
        // the machine it was measured on, and the difference is only visible on a tree where the
        // scan's first survivor is not the control bar — which is the tree nobody has seen and the
        // reason the scan was wrong to guess.
        // The identified bar must still SATISFY the thing callers want from it. `getControlBar`
        // ends with a branch that returns a lone labelled group holding no checkbox at all
        // (`:143`), so composing it unconditionally could hand back a "Control Bar" that no
        // transport control lives in — and `findTransportButton` would then search only that and
        // return nil, where the old scan would have found the working container further down.
        //
        // Raised by review as a real regression path, not a hypothetical: an accessor that answers
        // by NAME and a caller that needs a CAPABILITY are not the same question, and this is the
        // seam where a rename becomes a silent failure. Validating here keeps the discriminated
        // accessor's benefit — an unambiguous answer when it has one — without letting a labelled
        // shell shadow a container that actually works.
        // NOT `looksLikeTransportContainer`: its first branch matches on METADATA, so the shell
        // above — described "Control Bar", holding nothing — satisfies it. That was the first
        // attempt at this fix and the new test caught it returning the shell anyway. Name and
        // capability are different questions and this caller needs the second one.
        if let identified = resolution.element,
           !transportControlKeywordHits(in: identified, runtime: runtime.ax).isEmpty {
            return identified
        }

        let groups = AXHelpers.findAllDescendants(of: window, role: kAXGroupRole, maxDepth: 6, outsideContentTables: true, runtime: runtime.ax)
        let survivors = transportContainerCandidates(among: groups, runtime: runtime)
        if let candidate = survivors.first {
            // Reached only when `getControlBar` could NOT identify one, so more than one survivor
            // here means both the discriminated route and the keyword scan failed to resolve.
            //
            // The keyword scan over-accepts, and the cause is measured. It takes any container
            // holding two or more transport-keyword controls, and the arrange area qualifies on
            // substrings of labels that are not transport controls at all: "play" inside "Catch
            // Playhead", "loop" inside "Show/Hide Live Loops Grid". (The cause first written here
            // was "a track header holds a record-arm checkbox"; instrumenting the predicate
            // disproved it — `record` never matched.) The false-friend guard rejects those, and
            // survivors went 4 -> 2 on a one-track project. Measured again 2026-08-28 on this
            // machine: five survivors, and adding three tracks moved `gathered` by three while
            // leaving `survivors` at five — so the count is not a function of project size, and
            // what accounts for four versus five is not established.
            //
            // Whatever that count is, tree order was the wrong way to reduce it.
            //
            // Log lines below go to stderr, which the live-evidence harness discards
            // (`Scripts/livekit/evidence.py` runs the server with `stderr=DEVNULL`). They reach an
            // operator reading the server log and do NOT reach the evidence document — said rather
            // than left implied, because a line that cannot reach the channel the gate reads is not
            // "making it visible" to the gate.
            _ = candidate
            let finalists = transportContainerFinalists(among: survivors, runtime: runtime.ax)
            if finalists.count == 1 {
                return finalists[0]
            }
            // Refusing, not choosing. Reaching here means the discriminated route failed AND the
            // narrowed keyword scan cannot tell its candidates apart, which is a tree this code has
            // never been measured against. Every caller writes `?? …` or guards on nil, and
            // ADR-007's version policy is explicit that an unknown signature fails closed rather
            // than guessing — returning the first in tree order is the wrong-target behaviour that
            // policy names.
            Log.info(
                "getTransportBar: getControlBar did not identify one, \(survivors.count) groups "
                    + "matched the keyword scan and \(finalists.count) survived narrowing; "
                    + "refusing rather than picking one",
                subsystem: "ax"
            )
            return nil
        }

        return looksLikeTransportContainer(window, runtime: runtime.ax) ? window : nil
    }

    /// Every group the transport scan accepts, in tree order — split out so the count is a value a
    /// test can assert on rather than a number that exists only inside an `if let`.
    ///
    /// `first` of this is exactly what the previous `groups.first(where:)` returned, so extracting
    /// it changes nothing about which element is chosen.
    static func transportContainerCandidates(
        among groups: [AXUIElement],
        runtime: Runtime = .production
    ) -> [AXUIElement] {
        groups.filter { looksLikeTransportContainer($0, runtime: runtime.ax) }
    }

    /// The keyword scan's survivors, reduced by the discriminators `getControlBar` already applies.
    ///
    /// This answers the contract question the site deferred — whether "transport bar" and "control
    /// bar" name the same thing — and the evidence answered it rather than a preference:
    /// `getTransportBar` tries `getControlBar()` FIRST and every caller writes one or the other;
    /// `--probe-selection-census` measures both paths returning the SAME element on a live tree;
    /// and the group Logic labels is `Control Bar` / `컨트롤 막대`. They are one thing, so the scan
    /// narrows the way the discriminated route does instead of choosing by tree order.
    ///
    /// Split out for the reason the other predicates were: the census must call the same reduction
    /// the product runs, not a copy that can drift from it. A returned count other than one is what
    /// the site refuses on, so this is also the number worth measuring.
    /// The atlas selector for the control bar, by name.
    ///
    /// `.exactStrict` because that is what `getControlBar` uses: a container described exactly
    /// `Control Bar` / `컨트롤 막대` / `コントロールバー`, not one whose description merely contains
    /// it. A containment match would let `Hide Control Bar` be taken for the bar — the same
    /// false-friend class the keyword scan already fails on.
    ///
    /// Logic 12 exposes that container as `AXGroup`; Logic 13.0 build 7801 exposes the actual
    /// transport-bearing container as a top-level `AXToolbar` and leaves a same-named `AXGroup`
    /// containing only view toggles. Both measured roles are accepted; capability still decides
    /// between same-named candidates.
    ///
    /// Identity only. Whether the named bar actually HOLDS a transport control is a separate
    /// question, and `transportContainerFinalists` asks it separately.
    static let controlBarSelector = SemanticSelector(
        id: .controlBar,
        requiredRole: kAXGroupRole as String,
        alternateRoles: [kAXToolbarRole as String],
        allowedSubroles: [],
        titleAliases: [:],
        ancestorConstraints: [],
        attributePredicates: [
            .attributes([kAXDescriptionAttribute as String],
                        anyOf: AXLocalePolicy.controlBarGroupLabel.labels, mode: .exactStrict),
        ],
        geometryHint: nil,
        minimumConfidence: 0.6,
        ambiguityPolicy: .failClosed
    )

    /// The atlas selector for the transport's play control, inside the control bar.
    ///
    /// `controlBarSelector` names the bar and nothing else, which makes a coverage claim for it
    /// hollow: `.controlBar` reports `transport.play` and `transport.stop` as the operations its
    /// drift endangers, and removing the play checkbox from the bar left every adopted selector at
    /// full confidence. A baseline that says transport is qualified has to have looked at the thing
    /// transport uses.
    ///
    /// It also closes the empty-shell case. Two groups carry the bar's description (#628) and
    /// `getControlBar` falls back to a lone labelled one when none holds a control — so a capable
    /// bar losing its label while a named shell survives left the best score untouched. A shell has
    /// no play control, so this selector is missing there.
    ///
    /// MEASURED BY MIRROR, not resolved through — worth saying plainly. `findControlBarCheckbox`
    /// matches `AXTitle` first and `AXDescription` second against the same `AXLocalePolicy` set;
    /// this asks the description, which is the field a snapshot carries. The predicate is the same
    /// question, put to the evidence a fixture has.
    static let transportPlaySelector = SemanticSelector(
        id: .transportPlayButton,
        requiredRole: kAXCheckBoxRole as String,
        allowedSubroles: [],
        titleAliases: [:],
        ancestorConstraints: [],
        attributePredicates: [
            .attributes([kAXDescriptionAttribute as String],
                        anyOf: AXLocalePolicy.transportPlayControl.labels, mode: .exactStrict),
        ],
        geometryHint: nil,
        minimumConfidence: 0.6,
        ambiguityPolicy: .failClosed
    )

    static func transportContainerFinalists(
        among survivors: [AXUIElement],
        runtime: AXHelpers.Runtime = .production
    ) -> [AXUIElement] {
        if survivors.count <= 1 { return survivors }

        // Fourth atlas adoption, and a PARTIAL one — the limit is worth stating rather than working
        // around.
        //
        // This reduction has two discriminators. The label is an identity question and resolves
        // through the atlas below. The capability test is not: `transportControlKeywordHits`
        // searches the group's DESCENDANTS for transport controls, and ADR-007's evidence model is
        // about an element and its ANCESTORS — identifier, role, ancestor chain, attributes, title,
        // value, geometry. A subtree property is not in it.
        //
        // It could have been smuggled in as a synthetic attribute. It is not, because the site
        // already says why the two are separate: "Name and capability are different questions and
        // this caller needs the second one." Identity goes through the selector; capability stays
        // its own step.
        func labelled(_ pool: [AXUIElement]) -> [AXUIElement] {
            pool.filter { group in
                let candidate = AXResolvableCandidate.make(from: group, runtime: runtime)
                return resolve(controlBarSelector, in: [candidate], locale: "any") == .exact(index: 0)
            }
        }

        // CAPABILITY BEFORE NAME, and the order is load-bearing. The site's first branch already
        // says why — "Name and capability are different questions and this caller needs the
        // second one" — and #628 measured the shape that makes it concrete: a group described
        // `Control Bar` holding NOTHING, beside one that works. Narrowing by label first picks the
        // shell, which is the regression `Issue628TransportAmbiguityTests` exists to catch, and it
        // caught this function's first draft doing exactly that.
        //
        // Capability is `transportControlKeywordHits`, the SAME test the first branch validates
        // `getControlBar` with — not `getControlBar`'s own "holds a checkbox", which was this
        // function's second draft and which the same test also caught: it describes the real
        // Logic bar but not a container whose transport controls are buttons.
        let withControls = survivors.filter { group in
            !transportControlKeywordHits(in: group, runtime: runtime).isEmpty
        }
        if withControls.count == 1 { return withControls }
        if withControls.count > 1 {
            // Several bars hold a control; now the name is the discriminator that is left.
            let named = labelled(withControls)
            return named.count == 1 ? named : (named.isEmpty ? withControls : named)
        }

        // Nothing holds a control. A lone group that at least names itself is still more than tree
        // order — the same last resort `getControlBar` takes before giving up.
        let named = labelled(survivors)
        return named.count == 1 ? named : []
    }

    /// Locate Logic Pro's control bar (컨트롤 막대 / Control Bar) — the AXGroup/AXToolbar
    /// below the main arrange area that contains Play, Record, Cycle, Metronome,
    /// etc. as AXCheckBox widgets.
    static func getControlBar(runtime: Runtime = .production) -> AXUIElement? {
        guard !Task.isCancelled else { return nil }
        ReadTimeline.mark("main_window_resolve")
        guard let window = mainWindow(runtime: runtime) else {
            ReadTimeline.mark("main_window_missing")
            return nil
        }
        guard !Task.isCancelled else { return nil }
        if PeriodicRead.active {
            return periodicControlBar(in: window, runtime: runtime.ax)
        }
        ReadTimeline.mark("control_bar_census")
        let bar = getControlBar(in: window, runtime: runtime.ax)
        ReadTimeline.mark(bar == nil ? "control_bar_missing" : "control_bar_located")
        return bar
    }

    /// #1565 review: why a Control Bar lookup refused (a census cutoff, or a read it could not
    /// complete), so a transport read refuses with that reason. A plain nil would read as "no
    /// Control Bar" and fall back to a legacy container, which can publish another element's
    /// state as live.
    final class ControlBarRefusal: @unchecked Sendable {
        @TaskLocal static var current: ControlBarRefusal?
        private(set) var reason: String?
        func note(_ reason: String) { if self.reason == nil { self.reason = reason } }
    }

    static func refusedControlBar(_ reason: String) -> AXUIElement? {
        ControlBarRefusal.current?.note(reason)
        return nil
    }

    enum ControlBarResolution {
        case found(AXUIElement)
        /// The lookup completed and named no Control Bar; legacy discovery may run.
        case absent
        /// The lookup could not complete; nothing else may stand in for the bar.
        case refused(String)

        var element: AXUIElement? { if case .found(let bar) = self { return bar } else { return nil } }
    }

    /// Logic draws its Control Bar anew after some presses. An element that the lookup had listed can then be
    /// gone before its name is read (-25202, seen for Count In right after Metronome on Logic 13.0.1 in Korean).
    /// Nothing was decided from that lookup, so a complete new one may answer, twice at most.
    static func controlBarResolution(in window: AXUIElement? = nil, runtime: Runtime = .production) -> ControlBarResolution {
        var found = controlBarLookup(in: window, runtime: runtime)
        for _ in 0..<2 {
            guard case .refused(let reason) = found, reason.hasSuffix(":\(AXError.invalidUIElement.rawValue)"),
                  !PeriodicRead.active, !Task.isCancelled else { break }
            found = controlBarLookup(in: window, runtime: runtime)
        }
        return found
    }

    private static func controlBarLookup(in window: AXUIElement?, runtime: Runtime) -> ControlBarResolution {
        let box = ControlBarRefusal()
        let bar = ControlBarRefusal.$current.withValue(box) {
            if let window { return getControlBar(in: window, runtime: runtime.ax) }
            return getControlBar(runtime: runtime)
        }
        if let bar { return .found(bar) }
        if Task.isCancelled { return .refused("cancelled") }
        if let reason = box.reason { return .refused(reason) }
        return .absent
    }

    /// #1565: set by the background poller around its cycle. The periodic transport read must not
    /// repeat the complete depth-32 window census on every tick (it walks Logic 13's whole Browser
    /// each time); it reads the control bar it already located. Client reads and write
    /// verification never set this, so they keep the complete census as their proof.
    enum PeriodicRead {
        @TaskLocal static var active = false
    }

    /// The control bar located by the last complete census, and the window it was found in.
    final class ControlBarCache: @unchecked Sendable {
        private let lock = NSLock()
        private var window: AXUIElement?
        private var bar: AXUIElement?
        func get() -> (window: AXUIElement, bar: AXUIElement)? {
            lock.withLock { window.flatMap { w in bar.map { (w, $0) } } }
        }
        func set(window: AXUIElement, bar: AXUIElement) { lock.withLock { self.window = window; self.bar = bar } }
        func clear() { lock.withLock { window = nil; bar = nil } }
    }

    static let sharedControlBarCache = ControlBarCache()

    /// The cached bar when it is still the same window's labelled group/toolbar (two scalar reads,
    /// no AXChildren); otherwise one complete locate, which replaces the cache.
    static func periodicControlBar(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime,
        cache: ControlBarCache = sharedControlBarCache
    ) -> AXUIElement? {
        guard !Task.isCancelled else { return nil }
        if let cached = cache.get(), CFEqual(cached.window, window),
           let role = AXHelpers.getRole(cached.bar, runtime: runtime),
           !Task.isCancelled,
           role == kAXGroupRole as String || role == kAXToolbarRole as String,
           AXLocalePolicy.controlBarGroupLabel.matches(
            AXHelpers.getDescription(cached.bar, runtime: runtime) ?? "", mode: .exactStrict),
           !Task.isCancelled {
            return cached.bar
        }
        guard !Task.isCancelled else { return nil }
        cache.clear()
        guard let bar = getControlBar(in: window, runtime: runtime), !Task.isCancelled else { return nil }
        cache.set(window: window, bar: bar)
        return bar
    }

    /// The same discriminator, scoped to the window the caller actually acquired.
    static func getControlBar(in window: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
        guard !Task.isCancelled else { return nil }

        // #628: "Control Bar" is not a unique AXDescription. Measured on one arrange window, two
        // groups carry it — (10, 54, 1900, 58) with twenty direct checkboxes, and
        // (828, 58, 264, 48) with none. The loop that used to be here returned whichever the walk
        // reached first, which is the right one today and says nothing about why.
        //
        // The discriminator is the property callers actually depend on: this is the bar you can
        // find a transport control in. `findControlBarCheckbox` and its siblings all immediately
        // search it for a checkbox, so a candidate holding none cannot be what they meant, whatever
        // it is called.
        // #1565: a read the server deadline has abandoned is cancelled, and this walk covers the
        // whole window (Logic 13's Browser included). It must stop at the next node instead of
        // finishing, or it keeps AccessibilityChannel's actor busy and every later read queues
        // behind it until it ends. `permittingRead` below is that check.
        var labelled: [AXUIElement] = []
        if runtime.attributeValuesResult != nil {
            // Keep the fresh batched census on healthy trees. Logic 13 can reject a
            // multiple-attribute read on an unrelated descendant even though the same role and
            // children reads remain individually available, so a failed batch is followed by an
            // independent status-bearing scalar census of the whole window. The retry still has
            // the complete-traversal bound and ambiguity refusal; no failed branch is skipped.
            // #1565: each traversal is its own timed pass, so time between passes is not census time.
            let batchedPass = ReadTimeline.beginWalk("control_bar_census.batched")
            let batched = AXHelpers.censusDescendantResult(
                of: window, role: kAXGroupRole, maxDepth: 32, runtime: runtime,
                requiresCompleteTraversal: true, batchingRoleAndChildren: true,
                deduplicatingElements: true,
                alsoMatching: controlBarCandidateRoles,
                terminalRoles: [kAXButtonRole as String], leafRoles: controlBarCensusLeafRoles,
                readingAbortDetail: true,
                permittingRead: { ReadTimeline.tick(); return !Task.isCancelled },
                observingAbort: { ReadTimeline.noteAbort($0) }
            )
            if case .success = batched {
                ReadTimeline.endWalk(batchedPass, completed: true)
            } else {
                ReadTimeline.endWalk(batchedPass, completed: false)
            }
            // A cancelled census is not a failed batch that authorizes another complete walk.
            guard !Task.isCancelled else { return nil }
            let census: AXHelpers.Census
            switch batched {
            case .success(let observed):
                var matches = observed.matches
                let directChildren: [AXUIElement]
                let children = AXHelpers.getNonHelpAttributes(
                    window, [kAXChildrenAttribute as String], runtime: runtime,
                    permittingRead: { !Task.isCancelled })
                switch children[0] {
                case .success(.some(let raw)):
                    guard case .success(let observed) = AXHelpers.projectChildrenStatus(
                        .success, raw) else { return refusedControlBar("window_children_malformed") }
                    directChildren = observed
                case .success(.none): directChildren = []
                case .failure(let error): return refusedControlBar("window_children_unread:\(error.diagnosticLabel)")
                }
                var seen = AXHelpers.ElementIdentitySet()
                for child in directChildren {
                    guard !Task.isCancelled else { return nil }
                    guard seen.insert(child) else { continue }
                    let reading = AXHelpers.getNonHelpAttributes(
                        child, [kAXRoleAttribute as String], runtime: runtime,
                        permittingRead: { !Task.isCancelled })
                    guard case .success(.some(let rawRole)) = reading[0],
                          CFGetTypeID(rawRole) == CFStringGetTypeID(),
                          let role = rawRole as? String else { return refusedControlBar("window_child_role_unread") }
                    if role == kAXToolbarRole as String,
                       !matches.contains(where: { CFEqual($0, child) }) { matches.append(child) }
                }
                census = .init(
                    element: matches.count == 1 ? matches[0] : nil,
                    candidates: matches.count,
                    matches: matches)
            case .failure:
                let scalarPass = ReadTimeline.beginWalk("control_bar_census.scalar")
                let scalar = completeControlBarCensus(
                    of: window,
                    matching: controlBarCandidateRoles,
                    terminalRoles: [kAXButtonRole as String],
                    maxDepth: 32,
                    runtime: runtime,
                    leafRoles: controlBarCensusLeafRoles,
                    maxUniqueNodes: controlBarCensusUniqueNodeBudget, readingAbortDetail: true,
                    permittingRead: { ReadTimeline.tick(); return !Task.isCancelled },
                    observingAbort: { ReadTimeline.noteAbort($0) }
                )
                let observed: AXHelpers.Census
                switch scalar {
                case .success(let value): observed = value
                case .failure(let error):
                    ReadTimeline.endWalk(scalarPass, completed: false)
                    return refusedControlBar("control_bar_census_refused:\(error.diagnosticLabel)")
                }
                ReadTimeline.endWalk(scalarPass, completed: true)
                census = observed
            }
            for group in census.matches {
                guard !Task.isCancelled else { return nil }
                let reading: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    group, kAXDescriptionAttribute as String, runtime: runtime)
                guard !Task.isCancelled else { return nil }
                let description: String?
                switch reading {
                case .success(.some(let value)):
                    guard CFGetTypeID(value) == CFStringGetTypeID(), let text = value as? String else {
                        return refusedControlBar("candidate_description_malformed")
                    }
                    description = text
                case .failure(let error) where !error.isDefinitiveAbsence:
                    return refusedControlBar("candidate_description_unread:\(error.diagnosticLabel)")
                default: description = nil
                }
                if AXLocalePolicy.controlBarGroupLabel.matches(description ?? "", mode: .exactStrict) {
                    labelled.append(group)
                }
            }
        } else {
            // Preserve the existing scalar discovery contract for runtimes
            // without batching; do not expand unrelated readers' failure scope.
            let candidates = AXHelpers.findAllDescendants(
                of: window, role: kAXGroupRole, maxDepth: 8, outsideContentTables: true, runtime: runtime)
                + AXHelpers.findAllDescendants(
                    of: window, role: kAXToolbarRole, maxDepth: 8, outsideContentTables: true, runtime: runtime)
            labelled = candidates.filter { group in
                    AXLocalePolicy.controlBarGroupLabel.matches(
                        AXHelpers.getDescription(group, runtime: runtime) ?? "", mode: .exactStrict)
                }
        }
        var withControls: [AXUIElement] = []
        for group in labelled {
            if Task.isCancelled { break }
            if runtime.attributeValuesResult == nil {
                let controls = AXHelpers.findAllDescendants(
                    of: group, role: kAXCheckBoxRole, maxDepth: 4, outsideContentTables: true, runtime: runtime)
                if Task.isCancelled { break }
                if controls.contains(where: { exactTransportControl($0, runtime: runtime) }) {
                    withControls.append(group)
                }
                continue
            }
            let batchedControls = AXHelpers.censusDescendantResult(
                of: group, role: kAXCheckBoxRole, maxDepth: 4, runtime: runtime,
                requiresCompleteTraversal: true, batchingRoleAndChildren: true,
                permittingRead: { !Task.isCancelled })
            guard !Task.isCancelled else { return nil }
            let controls: AXHelpers.Census
            switch batchedControls {
            case .success(let observed): controls = observed
            case .failure:
                guard case .success(let observed) = completeControlBarCensus(
                    of: group,
                    matching: [kAXCheckBoxRole as String],
                    terminalRoles: [kAXButtonRole as String, kAXCheckBoxRole as String],
                    maxDepth: 4,
                    runtime: runtime,
                    deduplicatingElements: false,
                    permittingRead: { !Task.isCancelled }
                ) else { return refusedControlBar("control_bar_controls_census_refused") }
                controls = observed
            }
            var holdsTransportControl = false
            var unreadControlMetadata = false
            for control in controls.matches {
                guard !Task.isCancelled else { return nil }
                let role: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    control, kAXRoleAttribute as String, runtime: runtime)
                guard !Task.isCancelled else { return nil }
                guard case .success(.some(let observedRole)) = role else {
                    unreadControlMetadata = true
                    continue
                }
                guard observedRole == kAXCheckBoxRole as String else { continue }
                let title: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    control, kAXTitleAttribute as String, runtime: runtime)
                guard !Task.isCancelled else { return nil }
                let description: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    control, kAXDescriptionAttribute as String, runtime: runtime)
                guard !Task.isCancelled else { return nil }
                let readTitle: String?
                let readDescription: String?
                switch title {
                case .success(let value): readTitle = value
                case .failure(let error) where error.isDefinitiveAbsence: readTitle = nil
                case .failure:
                    unreadControlMetadata = true
                    continue
                }
                switch description {
                case .success(let value): readDescription = value
                case .failure(let error) where error.isDefinitiveAbsence: readDescription = nil
                case .failure:
                    unreadControlMetadata = true
                    continue
                }
                if exactTransportControl(title: readTitle, description: readDescription) {
                    holdsTransportControl = true
                }
            }
            if !holdsTransportControl && unreadControlMetadata {
                return refusedControlBar("control_bar_controls_metadata_unread")
            }
            if holdsTransportControl { withControls.append(group) }
        }
        // Exactly one, or nothing. Two bars that both hold transport controls is a tree this code
        // has never seen and must not guess about; the callers all fail closed on nil.
        guard !Task.isCancelled else { return nil }
        // #1677 review: two qualifying bars is an ambiguity, not an absence, so it refuses and
        // can never authorize the legacy fallback.
        let candidates = withControls.isEmpty ? labelled : withControls
        if candidates.count > 1 { return refusedControlBar("ambiguous_control_bar") }
        return controlBarCandidate(labelled: labelled, withControls: withControls)
    }

    /// Logic 13.0 build 7801 returns `AXError.failure` for `AXChildren` on an audio-patch
    /// `AXButton` even though its role is readable and the button is a leaf. A Control Bar is an
    /// `AXGroup` or `AXToolbar`, so that verified terminal role cannot conceal another candidate.
    /// Container read failures remain unknown and fail the whole census, as do missing roles and a
    /// non-empty tree beyond the depth bound.
    /// #1565: distinct elements a scalar Control Bar census may read before it refuses. Not
    /// measured on the reporter's tree; it only makes the fallback finite apart from the deadline.
    static let controlBarCensusUniqueNodeBudget = 20_000

    /// #1565: the Control Bar is window chrome, so the census follows `AXHelpers.contentTableRoles`.
    /// Pruning at AXRow instead was measured and dropped: 62 s batched, 2.7 s scalar per read with
    /// the Browser open.
    static let controlBarCensusLeafRoles: Set<String> = AXHelpers.contentTableRoles

    /// #1618: every scroll bar under `root`, the census the Tracks and Mixer viewport custody reads.
    /// The viewport is window chrome, so it follows `AXHelpers.contentTableRoles`: an open Event List
    /// answers AXChildren on its cells with -25200 on Logic 13.0 (7801), and a census that walked into
    /// it failed, which left inspect_session without associations and the send workflow refused.
    static func viewportScrollBarCensus(
        of root: AXUIElement, runtime: AXHelpers.Runtime,
        permittingRead: () -> Bool = { true },
        observingRole: (AXUIElement, String?) -> Void = { _, _ in },
        observingChildren: (AXUIElement, [AXUIElement]) -> Void = { _, _ in }
    ) -> Result<AXHelpers.Census, AXHelpers.AXStatusError> {
        let census = AXHelpers.censusDescendantResult(of: root, role: kAXScrollBarRole as String,
            maxDepth: 32, runtime: runtime, requiresCompleteTraversal: true, batchingRoleAndChildren: true,
            leafRoles: AXHelpers.contentTableRoles, permittingRead: permittingRead,
            observingRole: observingRole, observingChildren: observingChildren)
        guard case .success(let found) = census else { return census }
        // A scroll area that wraps a table or outline scrolls that table (the Event List, the
        // Browser), not the Tracks or Mixer viewport. On Logic 13.0 the Event List pane is not
        // listed among the window's children, so its scroll bar has no reciprocal path either.
        var kept: [AXUIElement] = []
        for bar in found.matches {
            guard permittingRead() else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
            guard let area: AXUIElement = AXHelpers.getAttribute(bar, kAXParentAttribute as String, runtime: runtime) else {
                kept.append(bar); continue
            }
            switch AXHelpers.childrenResult(area, runtime: runtime) {
            case .success(let siblings):
                let wrapsTable = siblings.contains { sibling in
                    (AXHelpers.getAttribute(sibling, kAXRoleAttribute as String, runtime: runtime) as String?)
                        .map(AXHelpers.contentTableRoles.contains) == true
                }
                if !wrapsTable { kept.append(bar) }
            case .failure(let error) where error.isDefinitiveAbsence: kept.append(bar)
            case .failure(let error): return .failure(error)
            }
        }
        return .success(AXHelpers.Census(element: kept.count == 1 ? kept[0] : nil, candidates: kept.count, matches: kept))
    }

    /// #1677 review: the one candidate rule for every Control Bar census (batched, scalar retry,
    /// strict transport activity): an AXGroup or AXToolbar at any depth.
    static let controlBarCandidateRoles: Set<String> = [kAXGroupRole as String, kAXToolbarRole as String]

    static func completeControlBarCensus(
        of root: AXUIElement,
        matching roles: Set<String>,
        terminalRoles: Set<String>,
        maxDepth: Int,
        runtime: AXHelpers.Runtime,
        leafRoles: Set<String> = [],
        deduplicatingElements: Bool = true,
        maxUniqueNodes: Int? = nil,
        readingAbortDetail: Bool = false,
        permittingRead: () -> Bool = { true },
        observingRole: (AXUIElement, String?) -> Void = { _, _ in },
        observingChildren: (AXUIElement, [AXUIElement]) -> Void = { _, _ in },
        observingAbort: (AXHelpers.CensusAbort) -> Void = { _ in }
    ) -> Result<AXHelpers.Census, AXHelpers.AXStatusError> {
        var matches: [AXUIElement] = []
        // Role/subrole of a failing element cost two more reads; only callers that ask pay them.
        func detail(_ element: AXUIElement, _ attribute: String, _ error: AXHelpers.AXStatusError,
                    depth: Int, knownRole: String? = nil) -> AXHelpers.CensusAbort {
            readingAbortDetail
                ? AXHelpers.abortDiagnostic(element, attribute: attribute, error: error, depth: depth,
                    knownRole: knownRole, runtime: runtime, permittingRead: permittingRead)
                : .init(attribute: attribute, error: error.diagnosticLabel, role: knownRole, subrole: nil, depth: depth)
        }
        var visited = AXHelpers.ElementIdentitySet()
        visited.insert(root)
        var trail: [(element: AXUIElement, index: Int)] = []
        let unavailable = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)

        func visit(_ element: AXUIElement, knownRole: String?, remaining: Int,
                   parent: AXUIElement?, index: Int?)
            -> Result<Void, AXHelpers.AXStatusError> {
            guard permittingRead() else { return .failure(unavailable) }
            let children: [AXUIElement]
            switch AXHelpers.childrenResult(element, runtime: runtime) {
            case .success(let observed): children = observed
            case .failure(let error) where error.isDefinitiveAbsence: children = []
            case .failure where knownRole.map(terminalRoles.contains) == true:
                guard permittingRead() else { return .failure(unavailable) }
                return .success(())
            case .failure(let error):
                observingAbort(detail(element, kAXChildrenAttribute as String, error,
                    depth: maxDepth - remaining, knownRole: knownRole).at(element, parent: parent, index: index)
                    .following(trail))
                return .failure(error)
            }
            guard permittingRead() else { return .failure(unavailable) }
            observingChildren(element, children)
            guard remaining > 0 else {
                for (childIndex, child) in children.enumerated() {
                    guard permittingRead() else { return .failure(unavailable) }
                    guard deduplicatingElements, visited.contains(child) else {
                        observingAbort(AXHelpers.CensusAbort(attribute: "depth_bound", error: "unvisited_descendant",
                            role: nil, subrole: nil, depth: maxDepth + 1).at(child, parent: element, index: childIndex)
                            .following(trail + [(child, childIndex)]))
                        return .failure(unavailable)
                    }
                }
                return .success(())
            }
            for (childIndex, child) in children.enumerated() {
                guard permittingRead() else { return .failure(unavailable) }
                // Without deduplication a repeated element is walked again, so a cycle reaches the
                // depth bound and refuses, as it did before #1565.
                guard visited.insert(child) || !deduplicatingElements else { continue }
                trail.append((child, childIndex))
                defer { trail.removeLast() }
                // #1565: deduplication bounds repeats; this bounds distinct elements, so the walk is
                // finite even before the deadline cancels it. Refuse with a named reason.
                if let maxUniqueNodes, visited.count - 1 > maxUniqueNodes {
                    observingAbort(AXHelpers.CensusAbort(attribute: "unique_nodes",
                        error: AXHelpers.AXStatusError.uniqueNodeBudgetExceeded.diagnosticLabel,
                        role: nil, subrole: nil, depth: maxDepth - remaining + 1)
                        .at(child, parent: element, index: childIndex).following(trail))
                    return .failure(.uniqueNodeBudgetExceeded)
                }
                let reading: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    child, kAXRoleAttribute as String, runtime: runtime)
                let role: String
                switch reading {
                case .success(.some(let observed)): role = observed
                case .success(.none):
                    observingAbort(detail(child, kAXRoleAttribute as String, .malformedAttribute,
                        depth: maxDepth - remaining + 1).at(child, parent: element, index: childIndex).following(trail))
                    return .failure(.malformedAttribute)
                case .failure(let error):
                    observingAbort(detail(child, kAXRoleAttribute as String, error,
                        depth: maxDepth - remaining + 1).at(child, parent: element, index: childIndex).following(trail))
                    return .failure(error)
                }
                guard permittingRead() else { return .failure(unavailable) }
                observingRole(child, role)
                if roles.contains(role) { matches.append(child) }
                if leafRoles.contains(role) { continue }
                if case .failure(let error) = visit(child, knownRole: role, remaining: remaining - 1, parent: element, index: childIndex) {
                    return .failure(error)
                }
            }
            return .success(())
        }

        switch visit(root, knownRole: nil, remaining: maxDepth, parent: nil, index: nil) {
        case .success:
            guard permittingRead() else { return .failure(unavailable) }
            return .success(.init(
                element: matches.count == 1 ? matches[0] : nil,
                candidates: matches.count,
                matches: matches
            ))
        case .failure(let error):
            return .failure(error)
        }
    }

    private static func exactTransportControl(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        exactTransportControl(
            title: AXHelpers.getTitle(element, runtime: runtime),
            description: AXHelpers.getDescription(element, runtime: runtime))
    }

    private static func exactTransportControl(title: String?, description: String?) -> Bool {
        let labels = [
            AXLocalePolicy.transportPlayControl,
            AXLocalePolicy.transportRecordControl,
            AXLocalePolicy.transportCycleControl,
            AXLocalePolicy.transportMetronomeControl,
            AXLocalePolicy.transportStopControl,
            AXLocalePolicy.transportRewindControl,
            AXLocalePolicy.transportForwardControl,
        ]
        return labels.contains { label in
            label.matches(title, mode: .exactStrict)
                || label.matches(description, mode: .exactStrict)
        }
    }

    /// Shared selection rule; strict callers preserve read failures before reaching it.
    private static func controlBarCandidate(labelled: [AXUIElement], withControls: [AXUIElement]) -> AXUIElement? {
        let candidates = withControls.isEmpty ? labelled : withControls
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Shows the Tempo tab of the main window's List Editors pane and returns what puts the pane back
    /// as it was; nil when it could not be shown. The Tempo tab answers its press as failed although
    /// it took (Logic 13.0, 2026-12-22). The menu command is not used: it opens a window of its own,
    /// which then is the main window (2026-12-23).
    static func showTempoTab(runtime: Runtime = .production) -> (() -> Void)? {
        guard let window = mainWindow(runtime: runtime), let bar = getControlBar(runtime: runtime) else { return nil }
        let buttons = controlBarCheckboxes(in: bar, runtime: runtime).filter {
            AXHelpers.getIdentifier($0, runtime: runtime.ax) == "controlBar/listEditorsButton"
        }
        guard buttons.count == 1 else { return nil }
        let button = buttons[0]
        func on(_ element: AXUIElement) -> Bool? {
            (AXHelpers.getValue(element, runtime: runtime.ax) as? NSNumber)?.boolValue
        }
        /// One press at most, judged by the state: Logic answers some presses as failed although they took.
        func reach(_ element: AXUIElement, _ desired: Bool) -> Bool {
            guard let now = on(element) else { return false }
            if now == desired { return true }
            _ = AXHelpers.performAction(element, kAXPressAction, runtime: runtime.ax)
            return ReadbackPoll.until(bound: 600_000, confirm: false) { on(element) == desired }
        }
        func tabs() -> [AXUIElement] {
            AXHelpers.findAllDescendants(of: window, role: kAXRadioButtonRole as String, maxDepth: 5, outsideContentTables: true, runtime: runtime.ax)
                .first { AXLocalePolicy.elementMatches($0, AXLocalePolicy.eventListTab, runtime: runtime.ax) }
                .flatMap { AXHelpers.getAttribute($0, kAXParentAttribute, runtime: runtime.ax) as AXUIElement? }
                .map { AXHelpers.getChildren($0, runtime: runtime.ax) } ?? []
        }
        guard let shown = on(button) else { return nil }
        guard reach(button, true) else { return nil }
        var row: [AXUIElement] = []
        _ = ReadbackPoll.until(bound: 1_000_000, step: 20_000, confirm: false) { row = tabs(); return !row.isEmpty }
        let before = row.first { on($0) == true }
        let restore = {
            if let before { _ = reach(before, true) }
            _ = reach(button, shown)
        }
        // Logic names this tab in every language as it names the tempo slider.
        guard let tab = row.first(where: {
            AXLocalePolicy.elementMatches($0, AXLocalePolicy.tempoSliderContainsLabel, runtime: runtime.ax)
        }), reach(tab, true) else {
            restore()
            return nil
        }
        return restore
    }

    /// The identifier Logic 13 gives the control bar's Stop button. It is not localized, and it
    /// is the only handle on that button that does not depend on its description, which changes
    /// with the transport (`정지   0` while playing, `처음으로 이동   ↩` when stopped).
    static let controlBarStopButtonIdentifier = "controlBar/stopButton"

    /// What the control bar's Stop button lookup found. Three outcomes, because they call for
    /// three different things: press it, take the older route, or press nothing.
    enum ControlBarStopButtonLookup {
        /// Exactly one AXButton carries the identifier.
        case found(AXUIElement)
        /// The tree was read and no button carries it: an older control bar.
        case absent
        /// An identifier or child read failed, or more than one button carries it. Neither says the
        /// button is absent, and the older route presses Play, which restarts playback on Logic 13.
        case unreadableOrAmbiguous(String)
    }

    /// The control bar's Stop button: an AXButton, not a checkbox, so `controlBarCheckboxes` never
    /// sees it. Only a button that carries the identifier is taken; a label match would be a guess
    /// in ten locales.
    static func lookupControlBarStopButton(
        in controlBar: AXUIElement,
        runtime: Runtime = .production
    ) -> ControlBarStopButtonLookup {
        switch AXHelpers.censusDescendantResult(
            of: controlBar, role: kAXButtonRole as String,
            identifier: controlBarStopButtonIdentifier, maxDepth: 4, runtime: runtime.ax
        ) {
        case .failure(let error):
            return .unreadableOrAmbiguous("an accessibility read failed (status \(error.raw))")
        case .success(let census):
            switch census.candidates {
            case 0: return .absent
            case 1: return census.matches.first.map { .found($0) } ?? .absent
            default: return .unreadableOrAmbiguous("\(census.candidates) buttons carry the Stop identifier")
            }
        }
    }

    /// Find an AXCheckBox inside Logic Pro's control bar by its name.
    /// Common names (Korean): `녹음` (Record), `재생` (Play), `사이클` (Cycle),
    /// `카운트 인` (Count-in), `메트로놈 클릭` (Metronome).
    /// English equivalents are also attempted as a fallback.
    static func findControlBarCheckbox(
        named labels: AXLocalePolicy.LabelSet,
        runtime: Runtime = .production
    ) -> AXUIElement? {
        guard let controlBar = getControlBar(runtime: runtime) else { return nil }
        return findControlBarCheckbox(
            among: controlBarCheckboxes(in: controlBar, runtime: runtime),
            matching: labels, runtime: runtime
        )
    }

    /// The control bar's checkboxes, collected once.
    ///
    /// Separated because the collection, not the matching, is what costs: every
    /// `findAllDescendants` is a recursive walk over Mach IPC, and a caller reading FOUR
    /// checkboxes used to pay for four walks of the bar plus four walks of the whole window
    /// to re-find the bar. Measured 2026-09-13 with `sample`: `logic_transport.goto_position`
    /// exceeded its 25s server deadline with 50 of 87 samples inside
    /// `readControlBarCheckboxValue` — all of it in `getControlBar`'s
    /// `AXHelpers.collectDescendants`, none of it in the dialog the operation exists to drive.
    /// The route was diagnosed as a German locale failure twice before the stack said otherwise.
    /// Not the open Customize popover: it hangs in the bar's own tree with a check box of the same
    /// name for every control, and pressing that one hides or shows the control (Logic 13.0, 2026-12-23).
    static func controlBarCheckboxes(
        in controlBar: AXUIElement,
        runtime: Runtime = .production
    ) -> [AXUIElement] {
        AXHelpers.findAllDescendants(
            of: controlBar, role: kAXCheckBoxRole, maxDepth: 4, runtime: runtime.ax, notEntering: "AXPopover"
        )
    }

    /// Match one already-collected checkbox set by name. Pure matching: no walk.
    /// Find a control-bar checkbox by the LabelSet that names it, in any language Logic ships.
    ///
    /// This took `named koreanName: String, englishName: String?` until 2026-09-16 — two languages,
    /// passed as literals by every caller, with a `switch englishName` mapping four of them onto a
    /// LabelSet as an afterthought. A German or Chinese Logic could not be matched at all: there
    /// was nowhere to put the label. `transport.stop` on a German Logic looked for `재생` and
    /// `Play` against a checkbox titled `Wiedergabe`.
    ///
    /// The LabelSet is the only parameter now, so a caller cannot express "these two languages"
    /// even by accident, and adding a locale is a rebuild rather than an edit here.
    static func findControlBarCheckbox(
        among checkboxes: [AXUIElement],
        matching labels: AXLocalePolicy.LabelSet,
        runtime: Runtime = .production
    ) -> AXUIElement? {
        // Prefer title match (AXTitle) — which is what `name of` returns in AS
        for cb in checkboxes {
            let title = AXHelpers.getTitle(cb, runtime: runtime.ax) ?? ""
            if labels.matches(title, mode: .exactStrict) { return cb }
        }
        // Fallback: description match
        for cb in checkboxes {
            let desc = AXHelpers.getDescription(cb, runtime: runtime.ax) ?? ""
            if labels.matches(desc, mode: .exactStrict) { return cb }
        }
        return nil
    }

    static func findControlBarCheckbox(
        matching labels: AXLocalePolicy.LabelSet,
        runtime: Runtime = .production
    ) -> AXUIElement? {
        guard let controlBar = getControlBar(runtime: runtime) else { return nil }
        // #628: the scope is the discriminator, and until now nothing said so. Measured on one
        // arrange window, "Solo" matches TWENTY checkboxes — one in the Control Bar and nineteen
        // track buttons. Scoping to the bar makes it unique, so `findDescendant` returned the right
        // element; it also would have returned SOME element, silently, had the scope ever widened.
        // Toggling a random track's solo instead of the transport's is the failure that hides
        // behind first-match.
        let census = AXLocalePolicy.censusDescendant(
            of: controlBar,
            role: kAXCheckBoxRole,
            matching: labels,
            maxDepth: 4,
            runtime: runtime.ax
        )
        return census.element
    }

    /// Find the `bar` component of Logic Pro's Control Bar playhead-position
    /// group. Its AX value is not assumed to be an absolute bar position.
    static func findControlBarBarSlider(runtime: Runtime = .production) -> AXUIElement? {
        findControlBarPlayheadPositionSlider(
            matching: AXLocalePolicy.barSliderLabel,
            runtime: runtime
        )
    }

    /// The sliders of the control bar's position display, bar first: bar and beat, and division and tick when the
    /// display shows them. Empty when the display shows no bars.
    static func playheadPositionSliders(runtime: Runtime = .production) -> [AXUIElement] {
        guard let controlBar = getControlBar(runtime: runtime),
              let display = AXHelpers.findAllDescendants(of: controlBar, role: kAXGroupRole, maxDepth: 8, runtime: runtime.ax).first(where: {
                  AXLocalePolicy.playheadPositionGroupLabel.matches(AXHelpers.getDescription($0, runtime: runtime.ax), mode: .exactStrict)
              }) else { return [] }
        let sliders = AXHelpers.findAllDescendants(of: display, role: kAXSliderRole, maxDepth: 8, runtime: runtime.ax)
        guard let bar = sliders.first,
              AXLocalePolicy.barSliderLabel.matches(AXHelpers.getDescription(bar, runtime: runtime.ax), mode: .exactStrict) else { return [] }
        return sliders
    }

    /// Locate a component slider below the named Playhead Position group. Logic
    /// 12.3 nests `bar` and `beat` beneath that group more deeply than the
    /// historical four-level control-bar scan, so resolve the structural owner
    /// first and then traverse its complete descendant subtree.
    private static func findControlBarPlayheadPositionSlider(
        matching labels: AXLocalePolicy.LabelSet,
        runtime: Runtime
    ) -> AXUIElement? {
        guard let controlBar = getControlBar(runtime: runtime) else { return nil }
        let groups = AXHelpers.findAllDescendants(
            of: controlBar, role: kAXGroupRole, maxDepth: 8, runtime: runtime.ax
        )
        guard let playheadPosition = groups.first(where: {
            AXLocalePolicy.playheadPositionGroupLabel.matches(
                AXHelpers.getDescription($0, runtime: runtime.ax), mode: .exactStrict
            )
        }) else { return nil }
        let componentSliders = AXHelpers.findAllDescendants(
            of: playheadPosition, role: kAXSliderRole, maxDepth: 8, runtime: runtime.ax
        )
        guard componentSliders.count == 2,
              componentSliders.contains(where: {
                  AXLocalePolicy.barSliderLabel.matches(
                      AXHelpers.getDescription($0, runtime: runtime.ax), mode: .exactStrict
                  )
              }),
              componentSliders.contains(where: {
                  AXLocalePolicy.beatSliderLabel.matches(
                      AXHelpers.getDescription($0, runtime: runtime.ax), mode: .exactStrict
                  )
              })
        else { return nil }
        return componentSliders.first(where: {
            labels.matches(AXHelpers.getDescription($0, runtime: runtime.ax), mode: .exactStrict)
        })
    }

    /// Find the 템포 / Tempo slider in Logic's control bar. Double-clicking
    /// this slider opens an inline numeric-entry overlay (see
    /// AXMouseHelper.doubleClick for the exact interaction).
    ///
    /// Search order:
    ///   1. `getControlBar()` subtree (production path — AXGroup "컨트롤 막대")
    ///   2. `getTransportBar()` subtree (fallback — AXToolbar or "Transport" group)
    ///   3. Main window's entire slider descendants (last-resort, also covers
    ///      test doubles that build a minimal AX tree without the wrapper groups)
    static func findTempoSlider(runtime: Runtime = .production) -> AXUIElement? {
        tempoSliderLookup(runtime: runtime).element
    }

    /// `found` is the slider; `refused` means the Control Bar lookup could not complete, so no
    /// fallback root may supply a slider in its place (#1565 review).
    static func tempoSliderLookup(runtime: Runtime = .production) -> ControlBarResolution {
        // Resolve the next fallback only after the preceding root had no tempo control. Eager
        // array construction repeated the window census even when the first root sufficed.
        let searchRoots: [() -> ControlBarResolution] = [
            { controlBarResolution(runtime: runtime) },
            { getTransportBar(runtime: runtime).map { .found($0) } ?? .absent },
            { mainWindow(runtime: runtime).map { .found($0) } ?? .absent },
        ]

        for resolve in searchRoots {
            guard !Task.isCancelled else { return .refused("cancelled") }
            let root: AXUIElement
            switch resolve() {
            case .refused(let reason): return .refused(reason)
            case .absent: continue
            case .found(let element): root = element
            }
            guard !Task.isCancelled else { return .refused("cancelled") }
            let sliders = AXHelpers.findAllDescendants(
                of: root, role: kAXSliderRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax
            )
            for s in sliders {
                guard !Task.isCancelled else { return .refused("cancelled") }
                let desc = (AXHelpers.getDescription(s, runtime: runtime.ax) ?? "").lowercased()
                guard !Task.isCancelled else { return .refused("cancelled") }
                if AXLocalePolicy.tempoSliderLabel.matches(desc, mode: .exactStrict) {
                    return .found(s)
                }
            }
        }
        return .absent
    }

    /// Find the `beat` component below Logic Pro 12.3's Playhead Position group.
    static func findControlBarBeatSlider(runtime: Runtime = .production) -> AXUIElement? {
        findControlBarPlayheadPositionSlider(
            matching: AXLocalePolicy.beatSliderLabel,
            runtime: runtime
        )
    }

    /// Read the current value (0/1) of a control-bar checkbox. Returns nil if
    /// the element can't be located or its value is not readable.
    static func readControlBarCheckboxValue(
        matching labels: AXLocalePolicy.LabelSet,
        runtime: Runtime = .production
    ) -> Bool? {
        guard let controlBar = getControlBar(runtime: runtime) else { return nil }
        return readControlBarCheckboxValue(
            among: controlBarCheckboxes(in: controlBar, runtime: runtime),
            matching: labels, runtime: runtime
        )
    }

    /// The same read against an already-collected checkbox set.
    ///
    /// A caller reading several controls of one bar takes the walk once. It returns `nil` for the
    /// same two reasons as the resolving form — no matching checkbox, or an unreadable value — so
    /// a bar that could not be located stays indistinguishable from a control that is not there,
    /// which is what every caller already handles.
    static func readControlBarCheckboxValue(
        among checkboxes: [AXUIElement],
        matching labels: AXLocalePolicy.LabelSet,
        runtime: Runtime = .production
    ) -> Bool? {
        guard let cb = findControlBarCheckbox(
            among: checkboxes, matching: labels, runtime: runtime
        ) else { return nil }
        if let n: NSNumber = AXHelpers.getAttribute(cb, kAXValueAttribute, runtime: runtime.ax) {
            // Mixed and malformed values do not establish a transport state.
            switch n.doubleValue {
            case 0: return false
            case 1: return true
            default: return nil
            }
        }
        if let b: Bool = AXHelpers.getAttribute(cb, kAXValueAttribute, runtime: runtime.ax) {
            return b
        }
        return nil
    }

}
