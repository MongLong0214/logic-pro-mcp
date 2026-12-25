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
// The selected-region bootstrap issues a fresh observation-local reference only.
// It cannot resolve an input string or confer note completeness or write authority.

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

    /// Keep both selections and the collector in one synchronous lifetime. No client of
    /// this type can construct a target, supply a region path or reuse a previous selection.
    static func read(
        runtime: AXLogicProElements.Runtime
    ) throws -> (read: Reader.PartialRead, binding: RegistryResolvedIdentityProof?) {
        var original: SelectedMIDIRegion?
        var renewed: SelectedMIDIRegion?
        let result = try Reader.read(
            selection: {
                let (selection, target) = try observe(runtime: runtime)
                if let original {
                    if let target, !original.sameTarget(as: target) { throw Reader.Refusal.selectionChanged }
                    renewed = target
                } else {
                    original = target
                }
                return selection
            },
            collectAttempt: { Reader.collect(target: original, runtime: runtime) }
        )
        guard let target = original, renewed != nil, target.populationProven,
              result.rawRegionPath.utf8.elementsEqual(target.region.name.utf8)
        else { return (result, nil) }
        let proof = RegistryResolvedIdentityProof(
            boundRegion: MIDIRegionReference(
                targetRef: TargetReference(rawValue: "rgn_" + UUID().uuidString), regionIndex: target.ordinal
            ),
            identity: ResolvedRegionIdentity(name: target.region.name, ordinal: target.ordinal, startTick: nil)
        )
        return (result, proof)
    }

    // One observation, three rules. Every list a claim rests on is read again after the last
    // sample of its members. The selection is the exact set of elements, and the closing lane read
    // must name the same elements the opening inventory read. A positive
    // selection has an AX item. Proving absence requires broader coverage.
    private static func observe(runtime: AXLogicProElements.Runtime) throws -> (Reader.SelectionObservation, Self?) {
        let ax = runtime.ax
        guard case .found(let window) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
              let content = uniqueContent(window: window, runtime: ax)
        else { throw Reader.Refusal.selectionUnreadable }
        let eventRows = EventListReadbackCollector.censusRows(in: window, runtime: ax)
        guard case .success(let inventory) = AccessibilityChannel.enumerateRegionItems(
                in: window, content: content, requiringCompleteTraversal: true, keepingOutOfView: true, eventRows: eventRows, insideTables: true, runtime: runtime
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
                in: window, runtime: runtime, eventRows: eventRows, insideTables: true),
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
            eventRows: eventRows, savedOrder: savedOrder, hasSelection: !selected.isEmpty,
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
            throw Reader.Refusal.regionBindingUnavailable
        }
        let populationProven = allTracksAccountedFor && completeWorkspace
        if selected.isEmpty {
            guard populationProven else { throw scopeFailure() }
            return (selection, nil)
        }
        guard selected.count == 1 else { return (selection, nil) }
        guard var target = binding?.target else { throw Reader.Refusal.regionBindingUnavailable }
        // A name-only Event List path cannot distinguish two lanes with
        // equally named regions. Allow an unbound read of existing rows,
        // never a minted owner or row materialization on that evidence.
        let uniquePath = inventory.regions.filter { $0.info.name == target.region.name }.count == 1
        target.populationProven = uniquePath && populationProven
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
        binding: (target: Self, children: [AXUIElement])?,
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
        eventRows: EventListReadbackCollector.CensusRows?, savedOrder: Bool, hasSelection: Bool,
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
        guard let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: runtime, eventRows: eventRows, insideTables: true),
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

    // A selected track can differ from the region's track. Follow the region's owner and
    // corroborate its complete track description against the rail, independently of geometry.
    private static func bind(
        item: AXUIElement, region: Reader.RegionIdentity, inventory: AccessibilityChannel.RegionEnumerationResult,
        headers: [AXUIElement], rail: [String], lanes: [AXUIElement],
        window: AXUIElement, content: AXUIElement, runtime: AXLogicProElements.Runtime
    ) -> (target: Self, children: [AXUIElement])? {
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
        else { return nil }
        let candidates = inventory.regions.filter { $0.info.trackIndex == region.trackIndex && $0.info.name == region.name }
        guard candidates.count == 1, let entry = candidates.first, CFEqual(entry.item, item),
              AccessibilityChannel.observedRegionKind(entry.info) == "midi",
              let area: AXUIElement = AXHelpers.getAttribute(entry.item, kAXParentAttribute, runtime: ax),
              AXHelpers.getRole(area, runtime: ax) == kAXLayoutAreaRole as String,
              let parent: AXUIElement = AXHelpers.getAttribute(area, kAXParentAttribute, runtime: ax), CFEqual(parent, content),
              AXLocalePolicy.trackContentExplicit.containsNormalized(AXHelpers.getDescription(content, runtime: ax) ?? ""),
              let owner: AXUIElement = AXHelpers.getAttribute(content, kAXWindowAttribute, runtime: ax),
              CFEqual(owner, window),
              case .success(let areas) = AXHelpers.childrenResult(content, runtime: ax),
              areas.elementsEqual(lanes, by: { CFEqual($0, $1) }),
              areas.indices.contains(region.trackIndex), CFEqual(areas[region.trackIndex], area),
              areas.filter({ CFEqual($0, area) }).count == 1,
              let members: [AXUIElement] = AXHelpers.getAttribute(area, kAXSelectedChildrenAttribute, runtime: ax),
              members.count == 1, CFEqual(members[0], entry.item),
              AccessibilityChannel.regionSelectionFlag(entry.item, runtime: ax) == true,
              let title = AXHelpers.getDescription(area, runtime: ax), !title.isEmpty,
              case .success(let children) = AXHelpers.childrenResult(area, runtime: ax),
              let ordinal = children.firstIndex(where: { CFEqual($0, entry.item) })
        else { return nil }

        guard rail.filter({ $0 == title }).count == 1, rail[region.trackIndex] == title else { return nil }
        // The population proof is attached by `observe` after its closing lane read.
        let target = Self(window: window, document: document, header: headers[region.trackIndex],
                          area: area, item: entry.item, region: region, ordinal: ordinal, populationProven: false)
        return (target, children)
    }

    func matches(window current: AXUIElement, path: String, runtime: AXLogicProElements.Runtime) -> Bool {
        guard CFEqual(window, current), path.utf8.elementsEqual(region.name.utf8),
              let observation = try? Self.observe(runtime: runtime), let target = observation.1 else { return false }
        return sameTarget(as: target)
    }

    var permitsMaterialization: Bool { populationProven }

    private func sameTarget(as other: Self) -> Bool {
        CFEqual(window, other.window) && document.utf8.elementsEqual(other.document.utf8)
            && CFEqual(header, other.header) && CFEqual(area, other.area) && CFEqual(item, other.item)
            && region == other.region && ordinal == other.ordinal && populationProven == other.populationProven
    }
}

#if FAULT_TEST_SEAM
enum RegionIdentityRegistrySeam {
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
