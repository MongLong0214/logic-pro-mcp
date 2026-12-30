import ApplicationServices
import Foundation

// Dedicated file for the query↔identity binding proof used by the MIDI note
// readback assessment. `RegistryResolvedIdentityProof` binds a requested region
// reference to the identity the registry resolved it to, so the assessment
// chokepoint can (1) confirm the proof resolves the SAME query it was handed and
// (2) field-compare the resolved identity against the independently observed
// identity — never trusting a caller-supplied "this identity matches" claim.
//
// Mint discipline: the initializer is fileprivate to THIS file; there
// is no Decodable conformance and no general-purpose factory. A caller therefore
// cannot forge a proof that binds an arbitrary identity to an arbitrary region.
// The server-scoped registry retains physical bindings separately from wire references.

struct RegistryResolvedIdentityProof: Equatable, Sendable {
    let boundRegion: MIDIRegionReference
    let identity: ResolvedRegionIdentity

    fileprivate init(boundRegion: MIDIRegionReference, identity: ResolvedRegionIdentity) {
        self.boundRegion = boundRegion
        self.identity = identity
    }
}

/// A synchronous observation retains the actual elements, never their process-local addresses.
/// No handles, project URL or remembered UI state survive in the wire reference.
struct SelectedMIDIRegion {
    typealias Reader = SelectedRegionEventListReader
    private let window: AXUIElement
    private let document: String
    private let header: AXUIElement
    private let area: AXUIElement
    private let item: AXUIElement
    private let region: Reader.RegionIdentity
    private let ordinal: Int
    private var populationProven: Bool
    private var savedOrderProven = false
    private var liveOrigin: Int64?
    private var startsOnBar: Bool?
    private var requiresExactOrigin = false
    var restoringViewport = false

    /// Keep both selections and the collector in one synchronous lifetime. No client of
    /// this type can construct a target, supply a region path or reuse a previous selection.
    static func read(runtime: AXLogicProElements.Runtime) throws
        -> (read: Reader.PartialRead, binding: RegistryResolvedIdentityProof?) {
        let attempt = try acquire(runtime: runtime, project: nil)
        return (attempt.read, attempt.binding)
    }

    enum ReferenceFailure: String, Error {
        case stale = "stale_region_ref"
        case sequence = "wrong_sequence_region"
    }

    // AX handles are retained only for CFEqual. All mutations of the bounded store are locked.
    struct RecordingBaseline: @unchecked Sendable {
        let project: StateCache.ProjectIdentity
        fileprivate let window: AXUIElement
        fileprivate let entries: [(AXUIElement, RegionInfo)]
    }

    static func recordingBaseline(_ project: StateCache.ProjectIdentity,
                                  runtime: AXLogicProElements.Runtime = .production) -> RecordingBaseline? {
        guard case .found(let window) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
              case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              let url = URL(string: document), url.isFileURL,
              url.standardizedFileURL.path.utf8.elementsEqual(project.path.utf8),
              let content = uniqueContent(window: window, runtime: runtime.ax)
        else {
            Log.info("MIDI recording baseline unavailable: window, project path or Arrange content", subsystem: "midi")
            return nil
        }
        guard case .success(let inventory) = AccessibilityChannel.enumerateRegionItems(
                in: window, content: content, requiringCompleteTraversal: true, keepingOutOfView: true,
                eventRows: EventListReadbackCollector.censusRows(in: window, runtime: runtime.ax),
                insideTables: true, runtime: runtime) else {
            Log.info("MIDI recording baseline unavailable: region traversal", subsystem: "midi")
            return nil
        }
        guard inventory.readsWholeTree, inventory.layoutItemCount == inventory.regions.count else {
            Log.info("MIDI recording baseline incomplete: whole=\(inventory.readsWholeTree) items=\(inventory.layoutItemCount) regions=\(inventory.regions.count)", subsystem: "midi")
            return nil
        }
        return RecordingBaseline(project: project, window: window, entries: inventory.regions.map { ($0.item, $0.info) })
    }

    private final class References: @unchecked Sendable {
        struct Entry {
            weak var cache: StateCache?
            let project: StateCache.ProjectIdentity
            let deadline = ContinuousClock.now.advanced(by: .seconds(900))
            let reference: MIDIRegionReference?
            let target: SelectedMIDIRegion?
            let recording: (RecordedMIDIIntent, AXUIElement, RegionInfo)?
        }
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        func save(_ key: String, _ entry: Entry) {
            lock.withLock {
                entries = entries.filter { $0.value.cache != nil && $0.value.deadline > .now }
                if entries.count >= 64, let oldest = entries.min(by: { $0.value.deadline < $1.value.deadline }) {
                    entries.removeValue(forKey: oldest.key)
                }
                entries[key] = entry
            }
        }
        func lookup(_ key: String, cache: StateCache, project: StateCache.ProjectIdentity?) -> Entry? {
            lock.withLock {
                guard let entry = entries[key], entry.cache === cache, entry.project == project,
                      entry.deadline > .now else { return nil }
                return entry
            }
        }
    }
    private static let references = References()

    static func recordingAddition(before: [AXUIElement], after: [AXUIElement]) -> Int? {
        var prior = AXHelpers.ElementIdentitySet()
        var current = AXHelpers.ElementIdentitySet()
        for item in before { prior.insert(item) }
        for item in after { current.insert(item) }
        let additions = after.indices.filter { !prior.contains(after[$0]) }
        guard prior.count == before.count, current.count == after.count,
              after.count == before.count + 1, additions.count == 1 else {
            Log.info("MIDI recording delta refused: before=\(before.count) distinctBefore=\(prior.count) after=\(after.count) distinctAfter=\(current.count) added=\(additions.count)", subsystem: "midi")
            return nil
        }
        return additions.first
    }

    // Deleting the emptied import lane can recreate unrelated AX region handles.
    // A verified move supplies a stronger local witness: an empty physical
    // destination now has one new item. Require every peer's facts to survive.
    static func relocatedAddition(before: [(AXUIElement, RegionInfo)], after: [(AXUIElement, RegionInfo)],
                                  track: Int) -> Int? {
        var prior = AXHelpers.ElementIdentitySet()
        var current = AXHelpers.ElementIdentitySet()
        let added = after.indices.filter { after[$0].1.trackIndex == track }
        guard track >= 0, after.count == before.count + 1, added.count == 1, let index = added.first,
              before.allSatisfy({ $0.1.trackIndex != track && prior.insert($0.0) }),
              after.allSatisfy({ current.insert($0.0) }), !prior.contains(after[index].0) else { return nil }
        let peers = after.filter { $0.1.trackIndex != track }
        for (old, new) in zip(before, peers) {
            let a = old.1, b = new.1
            guard a.trackIndex == b.trackIndex, a.startBar == b.startBar, a.endBar == b.endBar,
                  a.name.utf8.elementsEqual(b.name.utf8), a.kind == b.kind, a.rawHelp == b.rawHelp,
                  !prior.contains(new.0) || CFEqual(old.0, new.0) else { return nil }
        }
        return index
    }

    static func bindRecording(_ intent: RecordedMIDIIntent, cache: StateCache, region: RegionInfo,
                              movedTo: AXTrackBinding.Binding?, runtime: AXLogicProElements.Runtime = .production) -> String? {
        let before = intent.before
        guard let after = recordingBaseline(before.project, runtime: runtime) else { return nil }
        guard CFEqual(before.window, after.window) else {
            Log.info("MIDI recording window replaced", subsystem: "midi")
            return nil
        }
        if let movedTo {
            guard CFEqual(movedTo.window, after.window),
                  case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(
                    in: after.window, runtime: runtime),
                  headers.indices.contains(region.trackIndex), CFEqual(headers[region.trackIndex], movedTo.header),
                  headers.filter({ CFEqual($0, movedTo.header) }).count == 1
            else {
                Log.info("MIDI moved destination or peer inventory unconfirmed", subsystem: "midi")
                return nil
            }
        }
        let index: Int
        if let addition = recordingAddition(before: before.entries.map { $0.0 }, after: after.entries.map { $0.0 }) {
            index = addition
        } else {
            guard movedTo != nil,
                  let addition = relocatedAddition(before: before.entries, after: after.entries, track: region.trackIndex)
            else {
                Log.info("MIDI moved destination or peer inventory unconfirmed", subsystem: "midi")
                return nil
            }
            index = addition
        }
        let (item, info) = after.entries[index]
        guard AccessibilityChannel.observedRegionKind(info) == "midi", info.name.utf8.elementsEqual(region.name.utf8),
              info.trackIndex == region.trackIndex, info.startBar == region.startBar, info.endBar == region.endBar
        else {
            Log.info("MIDI recording result differs: track=\(info.trackIndex) bars=\(info.startBar)-\(info.endBar) sameName=\(info.name.utf8.elementsEqual(region.name.utf8))", subsystem: "midi")
            return nil
        }
        references.save(intent.id, .init(cache: cache, project: before.project, reference: nil,
                                         target: nil, recording: (intent, item, info)))
        return intent.id
    }

    struct BoundIntent: Sendable {
        let intent: RecordedMIDIIntent
        let reference: MIDIRegionReference
        fileprivate init(_ intent: RecordedMIDIIntent, _ reference: MIDIRegionReference) {
            self.intent = intent
            self.reference = reference
        }
    }

    static func projectChanged(_ before: StateCache.ProjectIdentity?, _ after: StateCache.ProjectIdentity?) -> Bool {
        guard let before, let after else { return false }
        return before.epoch != after.epoch || !before.path.utf8.elementsEqual(after.path.utf8)
    }

    static func readCurrent(cache: StateCache, reference: String? = nil, sequence: String? = nil, restoringViewport: Bool = false,
                            runtime: AXLogicProElements.Runtime = .production) async throws -> Reader.PartialRead {
        let before = await cache.currentProjectIdentity()
        let previous = reference.flatMap { references.lookup($0, cache: cache, project: before) }
        if reference != nil && previous?.target == nil { throw ReferenceFailure.stale }
        var expected: IndependentExpectedProof = .unproven
        if let sequence {
            guard let target = previous?.target, let bound = previous?.reference,
                  let (intent, item, info) = references.lookup(sequence, cache: cache, project: before)?.recording,
                  CFEqual(target.window, intent.before.window), CFEqual(target.item, item),
                  target.region.name.utf8.elementsEqual(info.name.utf8), target.region.trackIndex == info.trackIndex,
                  target.region.startBar == info.startBar, target.region.endBar == info.endBar
            else { throw ReferenceFailure.sequence }
            expected = .recorded(BoundIntent(intent, bound))
        }
        let attempt = try await acquireSettled(runtime: runtime, project: before, previous: previous,
                                               restoringViewport: restoringViewport)
        let after = await cache.currentProjectIdentity()
        guard !projectChanged(before, after),
              reference == nil || (before != nil && after != nil && attempt.binding != nil) else {
            throw Reader.ReadAttemptFailure(refusal: reference == nil ? .selectionChanged : .staleReference,
                rowSelectionWriteAttempted: attempt.read.rowSelectionWriteAttempted,
                rowSelectionRestored: attempt.read.rowSelectionRestored)
        }
        var result = attempt.read
        result.binding = attempt.binding
        guard before != nil, let after else {
            result.canonicalUnavailable = "project_identity_unread"
            return result
        }
        guard let target = attempt.target, let binding = attempt.binding else {
            result.canonicalUnavailable = "region_owner_unproven"
            return result
        }
        guard target.liveOrigin != nil, let url = URL(string: target.document), url.isFileURL,
              url.standardizedFileURL.path.utf8.elementsEqual(after.path.utf8) else {
            if reference != nil {
                throw Reader.ReadAttemptFailure(refusal: .staleReference,
                    rowSelectionWriteAttempted: result.rowSelectionWriteAttempted,
                    rowSelectionRestored: result.rowSelectionRestored)
            }
            result.canonicalUnavailable = target.liveOrigin == nil ? "whole_bar_origin_unproven" : "project_path_unconfirmed"
            return result
        }
        if reference == nil {
            references.save(binding.boundRegion.targetRef.rawValue, .init(cache: cache, project: after,
                reference: binding.boundRegion, target: target, recording: nil))
        }
        result.reusable = true
        if sequence != nil { result.comparison = .incompleteCannotVerify(reason: "incomplete observation") }
        guard let saved = attempt.saved, let assemble = attempt.assemble,
              let origin = binding.identity.startTick else { return result }
        let evidence = assemble(after.epoch)
        let snapshot = EventListMIDINoteReadbackProvider.snapshot(from: evidence)
        guard snapshot.complete, case let .live(witness) = evidence.timing else {
            result.canonicalUnavailable = snapshot.partialReason ?? "timing_unproven"
            Log.info("MIDI assessment incomplete: \(snapshot.partialReason ?? "timing")", subsystem: "midi")
            return result
        }
        let qualified = QualifiedProviderRegistry().permitsEventList(version: saved.version, build: saved.build,
                                                                     locale: saved.locale)
        let read = Reader.CanonicalRead(snapshot: snapshot, origin: origin, divisions: witness.timing.divisions,
                                        version: saved.version, build: saved.build, locale: saved.locale)
        if qualified {
            result.canonical = read
        } else {
            result.candidate = read
            result.canonicalUnavailable = "event_list_provider_unqualified"
        }
        if sequence != nil {
            result.comparison = verifyRegion(observed: snapshot, expected: expected)
        }
        return result
    }

    /// After a zoom or an export Logic lays the arrangement out again, and for some moments its scroll areas or the
    /// Event List do not answer whole (LB-245). Such a reading touched nothing: look again before refusing.
    static let settleTime = Duration.seconds(1)

    private static func acquireSettled(runtime: AXLogicProElements.Runtime, project: StateCache.ProjectIdentity?,
                                       previous: References.Entry?, restoringViewport: Bool) async throws
        -> (read: Reader.PartialRead, binding: RegistryResolvedIdentityProof?,
            assemble: ((UInt64) -> EventListReadbackEvidence)?, saved: SavedObservation?, target: Self?) {
        let deadline = ContinuousClock.now.advanced(by: settleTime)
        while true {
            do {
                return try acquire(runtime: runtime, project: project, previous: previous, restoringViewport: restoringViewport)
            } catch {
                let failure = error as? Reader.ReadAttemptFailure
                let unsettled: Bool
                switch failure?.refusal ?? (error as? Reader.Refusal) {
                case .selectionScopeIncomplete, .eventListContextChanged: unsettled = true
                case .staleReference: unsettled = previous != nil
                default: unsettled = false
                }
                guard unsettled, failure?.rowSelectionWriteAttempted != true, ContinuousClock.now < deadline,
                      (try? await Task.sleep(for: .milliseconds(100))) != nil else { throw error }
            }
        }
    }

    private static func acquire(runtime: AXLogicProElements.Runtime, project: StateCache.ProjectIdentity?,
                                previous: References.Entry? = nil, restoringViewport: Bool = false) throws
        -> (read: Reader.PartialRead, binding: RegistryResolvedIdentityProof?,
            assemble: ((UInt64) -> EventListReadbackEvidence)?, saved: SavedObservation?, target: Self?) {
        var saved: SavedObservation?
        var table: EventListReadbackCollector.ProbeObservation?
        var original: SelectedMIDIRegion?
        var renewed: SelectedMIDIRegion?
        var result = try Reader.read(
            selection: {
                let selection: Reader.SelectionObservation
                let target: Self?
                do { (selection, target) = try observe(runtime: runtime) }
                catch {
                    if previous != nil { throw Reader.Refusal.staleReference }
                    throw error
                }
                if let prior = previous?.target {
                    guard let target, prior.liveOrigin == target.liveOrigin, prior.sameTarget(as: target) else { throw Reader.Refusal.staleReference }
                }
                if let original {
                    if let target, !original.sameTarget(as: target) { throw Reader.Refusal.selectionChanged }
                    renewed = target
                } else {
                    original = target
                    original?.requiresExactOrigin = previous != nil
                    original?.restoringViewport = restoringViewport
                }
                return selection
            },
            collectAttempt: {
                saved = original?.savedObservation(project, runtime: runtime)
                let attempt = Reader.collect(target: original, runtime: runtime)
                table = try? attempt.result.get()
                return attempt
            }
        )
        if restoringViewport { result.soleSelectedIndex = table?.soleSelectedIndex }
        guard var target = original, let renewed, target.populationProven,
              result.rawRegionPath.utf8.elementsEqual(target.region.name.utf8)
        else { return (result, nil, nil, nil, nil) }
        // A missing bar witness cannot invalidate the legacy raw AX observation.
        // Neither a retained reference nor canonical timing may use a one-sided witness.
        if renewed.liveOrigin == nil { target.liveOrigin = nil }
        let proof = RegistryResolvedIdentityProof(
            boundRegion: previous?.reference ?? MIDIRegionReference(
                targetRef: TargetReference(rawValue: "rgn_" + UUID().uuidString), regionIndex: target.ordinal
            ),
            identity: ResolvedRegionIdentity(name: target.region.name, ordinal: target.ordinal, startTick: nil)
        )
        func partial(_ stage: String) -> (Reader.PartialRead, RegistryResolvedIdentityProof?,
                ((UInt64) -> EventListReadbackEvidence)?, SavedObservation?, Self?) {
            if project != nil { Log.info("MIDI read evidence missing: \(stage)", subsystem: "midi") }
            var raw = result
            if project != nil { raw.canonicalUnavailable = stage }
            return (raw, proof, nil, nil, target)
        }
        guard let saved else { return partial(target.savedOrderProven ? "clean_save_unread" : "saved_track_order_unproven") }
        guard renewed.savedObservation(project, runtime: runtime) == saved else { return partial("clean_save_not_reconfirmed") }
        guard let table, let harvest = table.selectedHarvest, let filters = table.selectedFilters else { return partial("harvest_or_filters_unread") }
        guard SavedEventTiming.eventCountMatches(table.rawItemCountText, total: table.rows.count, locale: saved.locale)
        else { return partial("event_count_unconfirmed") }
        guard let placement = saved.placement(named: target.region.name, track: target.region.trackIndex)
        else { return partial("saved_placement_unproven") }
        guard let liveOrigin = renewed.liveOrigin, liveOrigin == target.liveOrigin,
              liveOrigin == placement.origin,
              placement.length > 0, placement.length % (4 * LogicProjectData.Regions.ppq) == 0,
              target.region.endBar - target.region.startBar == placement.length / (4 * LogicProjectData.Regions.ppq)
        else { return partial("arrange_bounds_unconfirmed") }
        guard let timing = SavedEventTiming.resolve(table.rows, notes: placement.notes,
                                                    origin: placement.origin, locale: saved.locale)
        else { return partial("timing_or_note_occurrences_unconfirmed") }

        let bound = RegistryResolvedIdentityProof(boundRegion: proof.boundRegion, identity: .init(
            name: target.region.name, ordinal: target.ordinal, startTick: placement.origin))
        let witness = SelectedEventWitness(observed: .init(
            name: table.rawRegionPath, ordinal: renewed.ordinal, startTick: liveOrigin), timing: timing)
        return (result, bound, { epoch in
            EventListReadbackEvidence(
                variant: .desktop, logicBuild: .observed(version: saved.version, build: saved.build),
                requestedRegion: bound.boundRegion, resolvedIdentity: bound, observedRegion: .live(witness),
                projectEpochBefore: saved.project.epoch, projectEpochAfter: epoch,
                ppq: LogicProjectData.Regions.ppq, columnBinding: .headerIdentity(.live(witness)), filter: filters,
                itemCount: .init(rawCountText: table.rawItemCountText, semanticsProof: .live(witness)),
                harvest: .init(orderedRowKeys: harvest.orderedRowKeys, passA: harvest.passA,
                               passB: harvest.passB, exhaustion: .live(witness)),
                timing: .live(witness), calibration: timing.calibration)
        }, saved, target)
    }

    // One observation, three rules. Every list a claim rests on is read again after the last
    // sample of its members. The selection is the exact set of elements, and the closing lane read
    // must name the same elements the opening inventory read. A positive
    // selection has an AX item. Proving absence requires broader coverage.
    private static func observe(runtime: AXLogicProElements.Runtime, renewing: Bool = false) throws
        -> (Reader.SelectionObservation, Self?) {
        let ax = runtime.ax
        guard case .found(let window) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
              let content = uniqueContent(window: window, runtime: ax)
        else { throw Reader.Refusal.selectionUnreadable }
        let started = ContinuousClock.now
        defer {
            let elapsed = started.duration(to: .now)
            if elapsed > .seconds(2) {
                Log.info("MIDI region census took \(elapsed)", subsystem: "midi")
            }
        }
        // The opening and closing inventory include the full Event cell census.
        // During paging renew the physical Arrange target with the verified rail
        // reader. The collector separately renews the Event table and row order.
        let eventRows = renewing ? nil : EventListReadbackCollector.censusRows(in: window, runtime: ax)
        guard case .success(let inventory) = AccessibilityChannel.enumerateRegionItems(
                in: window, content: content, requiringCompleteTraversal: true, keepingOutOfView: true,
                eventRows: eventRows, insideTables: !renewing, runtime: runtime
              ),
              let selected = AccessibilityChannel.selectedRegionEntries(from: inventory, runtime: ax)
        else { throw Reader.Refusal.selectionUnreadable }
        let selection = Reader.SelectionObservation(
            scopeComplete: inventory.readsWholeTree, selected: selected.map { $0.identity }
        )
        // The lane aggregate includes offscreen children. Retain and verify those too.
        if inventory.hasClosedStack { throw Reader.Refusal.selectionGap(.closedStack) }
        if inventory.trackHeaderCount == 0 { throw Reader.Refusal.selectionEvidence(.headers) }
        if inventory.trackHeadersWithStackVisibilityGaps > 0 { throw Reader.Refusal.selectionEvidence(.stackState) }
        if inventory.layoutItemsWithUnreadableHelp > 0 { throw Reader.Refusal.selectionEvidence(.regionDetails) }
        if selected.count == 1, selected[0].identity.kind == "unknown" {
            throw Reader.Refusal.selectionEvidence(.regionKind)
        }
        guard selection.scopeComplete else { throw Reader.Refusal.selectionScopeIncomplete }
        guard case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(
                in: window, runtime: runtime),
              case .success(let lanes) = AXHelpers.childrenResult(content, runtime: ax)
        else { throw Reader.Refusal.selectionUnreadable }
        var sampled = [SampledList(content, kAXChildrenAttribute, lanes)]
        if let parent: AXUIElement = headers.first.flatMap({ AXHelpers.getAttribute($0, kAXParentAttribute, runtime: ax) }),
           case .success(let rows) = AXHelpers.childrenResult(parent, runtime: ax) {
            sampled.append(SampledList(parent, kAXChildrenAttribute, rows))
        }
        let rail = headers.compactMap { AXHelpers.getDescription($0, runtime: ax) }
        let binding = selected.count == 1
            ? bind(item: selected[0].item, region: selected[0].identity, inventory: inventory, headers: headers, rail: rail,
                   lanes: lanes, window: window, content: content, runtime: runtime)
            : nil
        let hidden = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime)
        var allTracksAccountedFor = false
        if let hidden,
           let legend: AXUIElement = AXHelpers.getAttribute(hidden.control, kAXParentAttribute, runtime: ax),
           case .success(let controls) = AXHelpers.childrenResult(legend, runtime: ax),
           controls.contains(where: { CFEqual($0, hidden.control) }) {
            sampled.append(SampledList(legend, kAXChildrenAttribute, controls))
            allTracksAccountedFor = hidden.shown
        }
        let savedOrder: Bool
        if hidden?.shown != false, headers.count == inventory.trackHeaderCount,
           case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) {
            savedOrder = SavedTrackRail.matchesRail(headers, in: window, document: document, runtime: runtime)
        } else { savedOrder = false }
        var timelineScrollable = false
        let completeWorkspace = workspaceCoverage(content: content, headers: headers, window: window, runtime: runtime,
            savedOrder: savedOrder, hasSelection: !selected.isEmpty,
            timelineScrollable: &timelineScrollable, sampled: &sampled)
        func scopeFailure() -> Reader.Refusal {
            if savedOrder && timelineScrollable { return .selectionGap(.timeline) }
            if hidden?.shown == false { return .selectionGap(.hidden) }
            if !savedOrder, SavedTrackRail.edited(window, ax) == true { return .selectionGap(.save) }
            return .selectionScopeIncomplete
        }
        // Logic exposes offscreen AX items in lane children and selected
        // children. Compare both sets before deciding whether a viewport
        // limit matters. Never use the absence of visible flags alone.
        if selected.isEmpty && !inventory.coversWholePopulation && !(savedOrder && completeWorkspace) {
            throw scopeFailure()
        }
        let aligned = try laneCoverage(lanes, rail: rail, inventory: inventory,
                                       selected: selected.map { $0.item }, binding: binding,
                                       sampled: &sampled, ax: ax)
        // A detached legend can still report its old children. Check the path
        // from the window and the visibility value again after sampling the lanes.
        if allTracksAccountedFor {
            guard let hidden,
                  let current = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime),
                  CFEqual(current.control, hidden.control), current.shown
            else { throw Reader.Refusal.selectionUnreadable }
        }
        if savedOrder {
            guard AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime)?.shown != false
            else { throw Reader.Refusal.selectionGap(.hidden) }
            guard SavedTrackRail.edited(window, ax) == false else { throw Reader.Refusal.selectionGap(.save) }
            allTracksAccountedFor = true
        }
        // Nothing is sampled after this point. A detached element can keep answering for its old
        // parent, so a list that changed since it was read voids the whole observation. Lists were
        // recorded outermost first; renew them innermost first so each container is read after
        // every list inside it, and the workspace's lane list is the very last read.
        guard sampled.reversed().allSatisfy({ $0.unchanged(ax) }) else { throw Reader.Refusal.selectionUnreadable }
        guard headers.count == inventory.trackHeaderCount, rail.count == headers.count, aligned else {
            if selected.isEmpty { throw Reader.Refusal.selectionScopeIncomplete }
            Log.info("MIDI rail alignment refused: headers=\(headers.count) labels=\(rail.count) lanes=\(lanes.count)", subsystem: "midi")
            throw Reader.Refusal.regionBindingUnavailable
        }
        let populationProven = allTracksAccountedFor && completeWorkspace
        if selected.isEmpty {
            guard populationProven else { throw scopeFailure() }
            return (selection, nil)
        }
        guard selected.count == 1 else { return (selection, nil) }
        guard let binding else {
            let index = selected[0].identity.trackIndex
            let matches = rail.indices.contains(index) ? rail.filter({ $0 == rail[index] }).count : 0
            Log.info("MIDI region binding refused: track=\(index) matchingHeaders=\(matches) regions=\(inventory.regions.count)", subsystem: "midi")
            throw Reader.Refusal.regionBindingUnavailable
        }
        var target = binding.target
        // A name-only Event List path cannot distinguish two lanes with
        // equally named regions. Allow an unbound read of existing rows,
        // never a minted owner or row materialization on that evidence.
        let uniquePath = inventory.regions.filter { $0.info.name == target.region.name }.count == 1
        target.populationProven = uniquePath && populationProven
        if binding.needsForwardProof && !target.populationProven {
            Log.info("MIDI forward owner refused: uniquePath=\(uniquePath) tracks=\(allTracksAccountedFor) workspace=\(completeWorkspace)", subsystem: "midi")
            throw Reader.Refusal.regionBindingUnavailable
        }
        target.savedOrderProven = savedOrder
        return (selection, target)
    }

    // Walk every structural role, including tab groups. Table data and editable text cannot
    // contain an Arrange workspace, and either can refuse its own children (a native text field
    // answers -25200). A failed read on anything else still refuses.
    private static let opaqueRoles = AXHelpers.contentTableRoles.union([kAXTextFieldRole as String])

    private static func uniqueContent(window: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
        var seen = AXHelpers.ElementIdentitySet()
        var content: AXUIElement?
        func scan(_ node: AXUIElement, depth: Int) -> Bool {
            guard depth <= 32 else { return false }
            guard seen.insert(node) else { return true }
            let children: [AXUIElement]
            switch AXHelpers.childrenResult(node, runtime: runtime) {
            case .success(let values): children = values
            case .failure(let error): return error.isDefinitiveAbsence
            }
            for child in children {
                guard let role = AXHelpers.getRole(child, runtime: runtime) else { return false }
                if opaqueRoles.contains(role) { continue }
                if role == kAXGroupRole as String {
                    let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                        child, kAXDescriptionAttribute, runtime: runtime
                    )
                    if case .failure(let error) = read, !error.isDefinitiveAbsence { return false }
                    if AXLocalePolicy.trackContentExplicit.containsNormalized((try? read.get()) ?? "") {
                        guard content == nil else { return false }
                        content = child
                    }
                }
                guard scan(child, depth: depth + 1) else { return false }
            }
            return true
        }
        return scan(window, depth: 0) ? content : nil
    }

    /// A list as one read returned it, to be read again after its members were sampled.
    private struct SampledList {
        let element: AXUIElement
        let attribute: String
        let list: [AXUIElement]

        init(_ element: AXUIElement, _ attribute: String, _ list: [AXUIElement]) {
            self.element = element
            self.attribute = attribute
            self.list = list
        }

        func unchanged(_ ax: AXHelpers.Runtime) -> Bool {
            let current: [AXUIElement]?
            if attribute == kAXChildrenAttribute {
                switch AXHelpers.childrenResult(element, runtime: ax) {
                case .success(let values): current = values
                case .failure(let error) where error.raw == AXError.noValue.rawValue
                    && list.isEmpty && AXHelpers.getChildCount(element, runtime: ax) == 0:
                    current = []
                case .failure: current = nil
                }
            } else {
                current = AXHelpers.getAttribute(element, attribute, runtime: ax)
            }
            return current?.elementsEqual(list, by: { CFEqual($0, $1) }) == true
        }
    }

    // Header i must describe lane i. Beyond the rail only empty space is allowed: an area that
    // structurally holds no child and no selection. Its description is not evidence either way
    // (Logic 13 answers -25201 for it); a readable track label there is a lane without a header.
    private static func laneCoverage(
        _ lanes: [AXUIElement], rail: [String],
        inventory: AccessibilityChannel.RegionEnumerationResult, selected expected: [AXUIElement],
        binding: LaneBinding?,
        sampled: inout [SampledList], ax: AXHelpers.Runtime
    ) throws -> Bool {
        var matches = !rail.isEmpty && lanes.count >= rail.count
        var selectedItems: [AXUIElement] = []
        var items: [AXUIElement] = []
        for (index, lane) in lanes.enumerated() {
            guard AXHelpers.getRole(lane, runtime: ax) == kAXLayoutAreaRole as String,
                  let selected: [AXUIElement] = AXHelpers.getAttribute(lane, kAXSelectedChildrenAttribute, runtime: ax)
            else { throw Reader.Refusal.selectionUnreadable }
            let children: [AXUIElement]
            switch AXHelpers.childrenResult(lane, runtime: ax) {
            case .success(let list): children = list
            // An empty selection says nothing about unselected regions. A
            // missing children value needs an independent count on both reads.
            case .failure(let error) where error.raw == AXError.noValue.rawValue
                && selected.isEmpty && AXHelpers.getChildCount(lane, runtime: ax) == 0:
                children = []
            case .failure: throw Reader.Refusal.selectionUnreadable
            }
            // Flattening all lanes preserves global order even when a region crosses
            // a track boundary. Confirm the exact list that supplied the ordinal.
            if let binding, CFEqual(lane, binding.target.area),
               !children.elementsEqual(binding.children, by: { CFEqual($0, $1) }) {
                throw Reader.Refusal.selectionUnreadable
            }
            sampled.append(SampledList(lane, kAXSelectedChildrenAttribute, selected))
            sampled.append(SampledList(lane, kAXChildrenAttribute, children))
            let label: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                lane, kAXDescriptionAttribute, runtime: ax
            )
            if rail.indices.contains(index) {
                if rail[index].isEmpty || (try? label.get()) != rail[index] { matches = false }
            } else if !children.isEmpty || (try? label.get())?.isEmpty == false {
                matches = false
            }
            var flagged: [AXUIElement] = []
            for child in children {
                guard let flag = AccessibilityChannel.regionSelectionFlag(child, runtime: ax),
                      selected.filter({ CFEqual($0, child) }).count == (flag ? 1 : 0)
                else { throw Reader.Refusal.selectionUnreadable }
                if flag { flagged.append(child) }
            }
            guard flagged.count == selected.count else { throw Reader.Refusal.selectionUnreadable }
            selectedItems.append(contentsOf: flagged)
            items.append(contentsOf: children)
        }
        // Exact members, never a count: the same number of selected regions can be other regions.
        guard selectedItems.elementsEqual(expected, by: { CFEqual($0, $1) }),
              items.elementsEqual(inventory.regions.map { $0.item }, by: { CFEqual($0, $1) })
        else { throw Reader.Refusal.selectionUnreadable }
        return matches
    }

    // The saved order accounts for vertical rows only. The timeline can
    // still omit a region sharing the displayed path on another horizontal page.
    private static func workspaceCoverage(
        content: AXUIElement, headers: [AXUIElement], window: AXUIElement, runtime: AXLogicProElements.Runtime,
        savedOrder: Bool, hasSelection: Bool,
        timelineScrollable: inout Bool, sampled: inout [SampledList]
    ) -> Bool {
        let ax = runtime.ax
        func parent(_ element: AXUIElement) -> AXUIElement? {
            AXHelpers.getAttribute(element, kAXParentAttribute, runtime: ax)
        }
        func disabled(_ bar: AXUIElement) -> Bool {
            guard let enabled: NSNumber = AXHelpers.getAttribute(bar, kAXEnabledAttribute, runtime: ax) else { return false }
            return CFGetTypeID(enabled) == CFBooleanGetTypeID() && !enabled.boolValue
        }
        guard let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: runtime),
              case .success(let rows) = AXHelpers.childrenResult(rail, runtime: ax),
              rows.count == headers.count, zip(rows, headers).allSatisfy({ CFEqual($0, $1) }),
              let left = parent(rail), let right = parent(content), !CFEqual(left, right),
              AXHelpers.getRole(left, runtime: ax) == kAXScrollAreaRole as String,
              AXHelpers.getRole(right, runtime: ax) == kAXScrollAreaRole as String,
              let split = parent(left), let peer = parent(right), CFEqual(split, peer),
              AXHelpers.getRole(split, runtime: ax) == kAXSplitGroupRole as String,
              case .success(let siblings) = AXHelpers.childrenResult(split, runtime: ax),
              siblings.filter({ CFEqual($0, left) }).count == 1,
              siblings.filter({ CFEqual($0, right) }).count == 1,
              case .success(let headerControls) = AXHelpers.childrenResult(left, runtime: ax),
              headerControls.filter({ CFEqual($0, rail) }).count == 1,
              case .success(let controls) = AXHelpers.childrenResult(right, runtime: ax),
              controls.filter({ CFEqual($0, content) }).count == 1
        else { return false }
        // A detached rail may still expose its old rows and parent. Renew its
        // membership after the rows, then renew both scroll areas in the split.
        sampled += [SampledList(split, kAXChildrenAttribute, siblings),
                    SampledList(left, kAXChildrenAttribute, headerControls),
                    SampledList(right, kAXChildrenAttribute, controls),
                    SampledList(rail, kAXChildrenAttribute, rows)]
        var axes = Set<String>()
        var horizontalEnabled = false
        for bar in controls where !CFEqual(bar, content) {
            guard let role = AXHelpers.getRole(bar, runtime: ax) else { return false }
            guard role == kAXScrollBarRole as String else { continue }
            guard let owner: AXUIElement = AXHelpers.getAttribute(bar, kAXWindowAttribute, runtime: ax),
                  CFEqual(owner, window), let container = parent(bar), CFEqual(container, right),
                  let orientation: String = AXHelpers.getAttribute(bar, kAXOrientationAttribute, runtime: ax),
                  axes.insert(orientation).inserted else { return false }
            if savedOrder && orientation == kAXVerticalOrientationValue as String { continue }
            if savedOrder, orientation == kAXHorizontalOrientationValue as String,
               let enabled: NSNumber = AXHelpers.getAttribute(bar, kAXEnabledAttribute, runtime: ax),
               CFGetTypeID(enabled) == CFBooleanGetTypeID(), enabled.boolValue {
                horizontalEnabled = true
                continue
            }
            guard disabled(bar),
                  let value: NSNumber = AXHelpers.getAttribute(bar, kAXValueAttribute, runtime: ax),
                  CFGetTypeID(value) == CFNumberGetTypeID(), value == 0 || value == 1,
                  // The deciding state again after the value read; the lists are renewed later.
                  disabled(bar) else { return false }
        }
        let validAxes = axes == [kAXHorizontalOrientationValue as String, kAXVerticalOrientationValue as String]
            || (savedOrder && axes == [kAXHorizontalOrientationValue as String])
        timelineScrollable = validAxes && horizontalEnabled
        return validAxes && (hasSelection || !horizontalEnabled)
    }

    private typealias LaneBinding = (target: Self, children: [AXUIElement], needsForwardProof: Bool)

    // A selected track can differ from the region's track. Follow the region's owner and
    // corroborate its complete track description against the rail, independently of geometry.
    private static func bind(
        item: AXUIElement, region: Reader.RegionIdentity, inventory: AccessibilityChannel.RegionEnumerationResult,
        headers: [AXUIElement], rail: [String], lanes: [AXUIElement],
        window: AXUIElement, content: AXUIElement, runtime: AXLogicProElements.Runtime
    ) -> LaneBinding? {
        func unavailable(line: Int = #line) -> LaneBinding? {
            Log.info("MIDI region owner refused at line \(line)", subsystem: "midi")
            return nil
        }
        let ax = runtime.ax
        guard case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              let url = URL(string: document), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/"), url.path != "/",
              inventory.readsWholeTree, inventory.nonRegionCount == 0,
              inventory.layoutItemCount == inventory.regions.count,
              // A missing description shortens the rail and shifts later track indices.
              headers.count == inventory.trackHeaderCount, rail.count == headers.count,
              headers.indices.contains(region.trackIndex),
              !region.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              region.kind == "midi", region.startBar > 0, region.endBar >= region.startBar,
              inventory.regions.allSatisfy({ !$0.info.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return unavailable() }
        let candidates = inventory.regions.filter { $0.info.trackIndex == region.trackIndex && $0.info.name == region.name }
        guard candidates.count == 1, let entry = candidates.first, CFEqual(entry.item, item),
              AccessibilityChannel.observedRegionKind(entry.info) == "midi" else { return unavailable() }
        guard let area: AXUIElement = AXHelpers.getAttribute(entry.item, kAXParentAttribute, runtime: ax),
              AXHelpers.getRole(area, runtime: ax) == kAXLayoutAreaRole as String else { return unavailable() }
        let laneParent: Result<AXUIElement?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            area, kAXParentAttribute, runtime: ax)
        // Logic 13 can return native AX failure for a non-focused lane's parent.
        // In that case require the unique physical item in the window-rooted
        // forward census, renewed by observe after checking every lane.
        var needsForwardProof = false
        let issue: String?
        switch laneParent {
        case .failure(let error) where error == .init(raw: AXError.failure.rawValue):
            guard inventory.regions.filter({ CFEqual($0.item, item) }).count == 1 else { return unavailable() }
            needsForwardProof = true
            issue = nil
        case .failure(let error): issue = error.diagnosticLabel
        case .success(nil): issue = "absent"
        case .success(let parent?): issue = CFEqual(parent, content) ? nil : "different"
        }
        if let issue {
            let indices = lanes.indices.filter { CFEqual(lanes[$0], area) }
            Log.info("MIDI lane parent=\(issue) forwardIndices=\(indices) expected=\(region.trackIndex)", subsystem: "midi")
            return unavailable()
        }
        guard AXLocalePolicy.trackContentExplicit.containsNormalized(AXHelpers.getDescription(content, runtime: ax) ?? ""),
              let owner: AXUIElement = AXHelpers.getAttribute(content, kAXWindowAttribute, runtime: ax),
              CFEqual(owner, window) else { return unavailable() }
        guard case .success(let areas) = AXHelpers.childrenResult(content, runtime: ax),
              areas.elementsEqual(lanes, by: { CFEqual($0, $1) }) else { return unavailable() }
        guard areas.indices.contains(region.trackIndex), CFEqual(areas[region.trackIndex], area),
              areas.filter({ CFEqual($0, area) }).count == 1 else { return unavailable() }
        guard let members: [AXUIElement] = AXHelpers.getAttribute(area, kAXSelectedChildrenAttribute, runtime: ax) else { return unavailable() }
        guard members.count == 1, CFEqual(members[0], entry.item) else { return unavailable() }
        guard AccessibilityChannel.regionSelectionFlag(entry.item, runtime: ax) == true else { return unavailable() }
        guard let title = AXHelpers.getDescription(area, runtime: ax), !title.isEmpty else { return unavailable() }
        guard case .success(let children) = AXHelpers.childrenResult(area, runtime: ax),
              let ordinal = children.firstIndex(where: { CFEqual($0, entry.item) })
        else { return unavailable() }

        guard rail.filter({ $0 == title }).count == 1, rail[region.trackIndex] == title else { return unavailable() }
        // The population proof is attached by `observe` after its closing lane read.
        var target = Self(window: window, document: document, header: headers[region.trackIndex],
                          area: area, item: entry.item, region: region, ordinal: ordinal, populationProven: false)
        target.startsOnBar = AccessibilityChannel.regionStartsOnBar(help: entry.info.rawHelp)
        target.liveOrigin = barOrigin(help: entry.info.rawHelp, start: region.startBar, end: region.endBar)
        return (target, children, needsForwardProof)
    }

    // Logic includes sub-bar units when a placement starts off the bar.
    // Convert only in the explicit fixed 4/4 scope checked by placement().
    static func barOrigin(help: String?, start: Int, end: Int) -> Int64? {
        guard let help, start > 0, end > start,
              AccessibilityChannel.parseRegionBars(from: help) == (start, end),
              AccessibilityChannel.regionStartsOnBar(help: help) == true else { return nil }
        let (tick, overflow) = Int64(start - 1).multipliedReportingOverflow(by: Int64(4 * LogicProjectData.Regions.ppq))
        return overflow ? nil : tick
    }

    func matches(window current: AXUIElement, path: String, runtime: AXLogicProElements.Runtime) -> Bool {
        guard CFEqual(window, current), path.utf8.elementsEqual(region.name.utf8),
              let observation = try? Self.observe(runtime: runtime, renewing: true), let target = observation.1 else { return false }
        return (!requiresExactOrigin || liveOrigin == target.liveOrigin) && sameTarget(as: target)
    }

    var permitsMaterialization: Bool { populationProven }

    static func editTarget(_ reference: String, cache: StateCache, project: StateCache.ProjectIdentity) -> Self? {
        guard var target = references.lookup(reference, cache: cache, project: project)?.target,
              target.liveOrigin != nil else { return nil }
        target.requiresExactOrigin = true
        return target
    }

    func currentForEdit(clean: Bool) -> Bool {
        guard let current = AXLogicProElements.mainWindow(runtime: .production),
              matches(window: current, path: region.name, runtime: .production) else { return false }
        return !clean || SavedTrackRail.edited(current, AXLogicProElements.Runtime.production.ax) == false
    }

    static func barAlignmentChanged(_ before: Bool?, _ after: Bool?) -> Bool {
        guard let before, let after else { return false }
        return before != after
    }

    private func sameTarget(as other: Self) -> Bool {
        CFEqual(window, other.window) && document.utf8.elementsEqual(other.document.utf8)
            && CFEqual(header, other.header) && CFEqual(area, other.area) && CFEqual(item, other.item)
            && !Self.barAlignmentChanged(startsOnBar, other.startsOnBar)
            && region == other.region && ordinal == other.ordinal && populationProven == other.populationProven
    }
}

#if FAULT_TEST_SEAM
enum RegionIdentityRegistrySeam {
    static func recording(_ events: [SMFWriter.NoteEvent], region: MIDIRegionReference) throws -> IndependentExpectedProof {
        let baseline = SelectedMIDIRegion.RecordingBaseline(project: .init(epoch: 1, path: "/fixture"),
            window: AXUIElementCreateApplication(130001), entries: [])
        let intent = try RecordedMIDIIntent.fixture(events, before: baseline)
        return .recorded(.init(intent, region))
    }

    /// Test-only mint. This is a test seam, NOT a security boundary: it is
    /// compiled solely for debug fixtures.
    static func mint(
        boundRegion: MIDIRegionReference,
        identity: ResolvedRegionIdentity
    ) -> RegistryResolvedIdentityProof {
        RegistryResolvedIdentityProof(boundRegion: boundRegion, identity: identity)
    }
}
#endif

/// Only issued after a matching clean save brackets the actual AX harvest.
/// No constructor or saved-note array escapes the selected-region read.
struct SelectedEventWitness: Sendable {
    let observed: ResolvedRegionIdentity
    let timing: SavedEventTiming
    fileprivate init(observed: ResolvedRegionIdentity, timing: SavedEventTiming) {
        self.observed = observed
        self.timing = timing
    }
}

extension SelectedMIDIRegion {
    struct SavedObservation: Equatable, Sendable {
        let project: StateCache.ProjectIdentity
        let bytes: Data
        let modified: Date
        let locale: String
        let version: String
        let build: String

        func placement(named name: String, track: Int) -> (origin: Int64, length: Int, notes: [LogicProjectData.Note])? {
            func unavailable(line: Int = #line) -> (origin: Int64, length: Int, notes: [LogicProjectData.Note])? {
                Log.info("MIDI saved placement refused at line \(line)", subsystem: "midi")
                return nil
            }
            guard let data = try? LogicProjectData(bytes: Array(bytes)),
                  let names = SavedTrackRail.names(in: data), names.indices.contains(track),
                  let run = try? data.arrangeRun() else { return unavailable() }
            // timeSignatures() has a display fallback. Require a real signature event.
            let meters = data.sequences().prefix(6).flatMap { data.events(of: $0.events) }.filter { $0.type == 0x30 }
            guard meters.count == 1, let meter = meters.first, meter.tick <= LogicProjectData.Regions.barOne,
                  data.bytes[meter.head + 12] == 4, data.bytes[meter.head + 11] == 2,
                  data.timeSignatures() == [.init(tick: meter.tick, numerator: 4, denominator: 4)] else { return unavailable() }
            // regions() deliberately omits empty MIDI sequences. Identify the song
            // through its enclosing Arrange run, never through an empty name match.
            guard let first = run.first, let last = run.last else { return unavailable() }
            let containers = data.sequences().filter {
                $0.header.start < data.records[first].start && $0.events.start > data.records[last].start
            }
            guard containers.count == 1, let container = containers.first else { return unavailable() }
            let placements = data.events(of: container.events).filter { $0.type == LogicProjectData.Regions.midiEntry }
            guard placements.allSatisfy({ $0.lines.count >= 4 }) else { return unavailable() }
            let named = placements.filter { event in
                let slot = LogicProjectData.u32(data.bytes, event.head + LogicProjectData.Regions.slotAt)
                return data.sequence(slot: slot).flatMap { data.sequenceName($0.header) } == name
            }
            guard named.count == 1, let event = named.first else { return unavailable() }
            let slot = LogicProjectData.u32(data.bytes, event.head + LogicProjectData.Regions.slotAt)
            guard let seq = data.sequence(slot: slot),
                  data.sequences().filter({ LogicProjectData.u16(data.bytes, $0.header.start + LogicProjectData.Markers.slotAt) == slot }).count == 1,
                  data.sequenceName(seq.header)?.utf8.elementsEqual(name.utf8) == true,
                  LogicProjectData.u16(data.bytes, event.head + 16) == data.arrangeRows(run)[track].objectID,
                  data.bytes[event.head + 13] & LogicProjectData.Regions.loopBit == 0,
                  data.nameEnd(seq.header) + 228 <= seq.header.end,
                  LogicProjectData.u32(data.bytes, data.nameEnd(seq.header) + 4) == 0 else { return unavailable() }
            let origin = LogicProjectData.u32(data.bytes, event.head + 4) - LogicProjectData.Regions.entryBarOne
            let length = LogicProjectData.u32(data.bytes, data.nameEnd(seq.header) + 60)
            guard origin >= 0, length > 0,
                  LogicProjectData.u32(data.bytes, data.nameEnd(seq.header) + 224) == origin else { return unavailable() }
            if seq.events.payloadSize == 16, LogicProjectData.u16(data.bytes, seq.events.payload) == 0xF1 {
                return (Int64(origin), length, [])
            }
            let entries = data.regions().filter { $0.name == name }
            guard entries.count == 1, let entry = entries.first, entry.name.utf8.elementsEqual(name.utf8),
                  entry.trackObject == data.arrangeRows(run)[track].objectID, entry.kind == .midi,
                  entry.aliases == 1, !entry.looped, !entry.keyEvent, entry.offset == 0,
                  entry.start >= LogicProjectData.Regions.barOne, let sequence = entry.sequence,
                  entry.entryHead == event.head, entry.slot == slot,
                  let content = data.midiContent(sequence), !content.events.isEmpty,
                  content.events.allSatisfy({ $0.type & 0xF0 == 0x90 }) else { return unavailable() }
            let regions = data.midiRegions().filter { $0.slot == entry.slot }
            guard regions.count == 1, let saved = regions.first, saved.name.utf8.elementsEqual(name.utf8),
                  saved.notes.count == content.events.count else { return unavailable() }
            return (Int64(origin), length, saved.notes)
        }
    }

    private func savedObservation(_ project: StateCache.ProjectIdentity?,
                                  runtime: AXLogicProElements.Runtime) -> SavedObservation? {
        let reader = LogicProjectFileReader.Runtime.production
        guard populationProven, savedOrderProven, let project, !Task.isCancelled,
              let url = URL(string: document), url.standardizedFileURL.path.utf8.elementsEqual(project.path.utf8),
              let path = LogicProjectFileReader.validatePath(url.path),
              let file = try? OfflineProjectEditor.projectDataURL(path.bundle),
              file.path == path.bundle.appendingPathComponent("Alternatives/000/ProjectData").path,
              file.resolvingSymlinksInPath().path == file.path,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              SavedTrackRail.edited(window, runtime.ax) == false,
              let stamp = reader.mtime(file), let bytes = reader.readPlistData(file),
              bytes.count <= LogicProjectFileReader.maxPlistBytes, reader.mtime(file) == stamp,
              LogicProTarget.current.variant == .desktop,
              case .locale(let locale) = AXLogicProElements.logicUILocaleIdentifierRead(runtime: runtime),
              let version = ProcessUtils.logicProVersion(), !version.isEmpty,
              let build = ProcessUtils.logicProBuild(), !build.isEmpty else { return nil }
        return SavedObservation(project: project, bytes: bytes, modified: stamp, locale: locale,
                                version: version, build: build)
    }
}
