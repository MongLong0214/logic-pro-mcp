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
    private let populationProven: Bool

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

    private static func observe(runtime: AXLogicProElements.Runtime) throws -> (Reader.SelectionObservation, Self?) {
        guard case .found(let window) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
              let content = uniqueContent(window: window, runtime: runtime.ax),
              case .success(let inventory) = AccessibilityChannel.enumerateRegionItems(
                in: window, content: content, requiringCompleteTraversal: true, runtime: runtime
              ),
              let selection = AccessibilityChannel.selectedRegionObservation(from: inventory, runtime: runtime.ax)
        else { throw Reader.Refusal.selectionUnreadable }
        // The lane aggregate includes offscreen children that the visible inventory omits.
        guard selection.scopeComplete else { throw Reader.Refusal.selectionScopeIncomplete }
        guard case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime),
              case .success(let lanes) = AXHelpers.childrenResult(content, runtime: runtime.ax)
        else { throw Reader.Refusal.selectionUnreadable }
        let rail = headers.compactMap { AXHelpers.getDescription($0, runtime: runtime.ax) }
        let coverage = try laneCoverage(lanes, rail: rail, inventory: inventory,
                                        expected: selection.selected.count, ax: runtime.ax)
        guard headers.count == inventory.trackHeaderCount, rail.count == headers.count,
              coverage != .mismatch, coverage == .complete || !selection.selected.isEmpty else {
            if selection.selected.isEmpty { throw Reader.Refusal.selectionScopeIncomplete }
            throw Reader.Refusal.regionBindingUnavailable
        }
        guard selection.selected.count == 1, let region = selection.selected.first else { return (selection, nil) }
        guard let document: String = AXHelpers.getAttribute(window, kAXDocumentAttribute, runtime: runtime.ax),
              let url = URL(string: document), url.isFileURL, !url.path.isEmpty,
              let binding = bind(region: region, inventory: inventory, headers: headers, rail: rail,
                                 lanes: lanes, coverage: coverage, window: window, content: content,
                                 document: document, runtime: runtime)
        else { throw Reader.Refusal.regionBindingUnavailable }
        return (selection, binding)
    }

    // Walk every structural role, including tab groups. Table data cannot
    // contain an Arrange workspace and can have independently unreadable cells.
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
                if AXHelpers.contentTableRoles.contains(role) { continue }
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

    private enum LaneCoverage { case complete, observationOnly, mismatch }

    // Header i must describe lane i. Extra areas can contain neither regions nor selections.
    // An unreadable label on an empty extra area cannot prove the population complete,
    // but it does not change the owner of a visible selection within the matched rail.
    private static func laneCoverage(
        _ lanes: [AXUIElement], rail: [String], inventory: AccessibilityChannel.RegionEnumerationResult,
        expected: Int, ax: AXHelpers.Runtime
    ) throws -> LaneCoverage {
        var matches = !rail.isEmpty && lanes.count >= rail.count
        var uncertain = false
        var count = 0
        var items: [AXUIElement] = []
        for (index, lane) in lanes.enumerated() {
            guard AXHelpers.getRole(lane, runtime: ax) == kAXLayoutAreaRole as String,
                  let selected: [AXUIElement] = AXHelpers.getAttribute(lane, kAXSelectedChildrenAttribute, runtime: ax)
            else { throw Reader.Refusal.selectionUnreadable }
            let children: [AXUIElement]
            switch AXHelpers.childrenResult(lane, runtime: ax) {
            case .success(let list): children = list
            case .failure(let error) where error.raw == AXError.noValue.rawValue && selected.isEmpty: children = []
            case .failure: throw Reader.Refusal.selectionUnreadable
            }
            let label: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                lane, kAXDescriptionAttribute, runtime: ax
            )
            if rail.indices.contains(index) {
                if rail[index].isEmpty || (try? label.get()) != rail[index] { matches = false }
            } else {
                if !children.isEmpty || (try? label.get())?.isEmpty == false { matches = false }
                if case .failure(let error) = label, !error.isDefinitiveAbsence { uncertain = true }
            }
            var flags = 0
            for child in children {
                guard let flag: NSNumber = AXHelpers.getAttribute(child, kAXSelectedAttribute, runtime: ax),
                      flag == 0 || flag == 1,
                      selected.filter({ CFEqual($0, child) }).count == flag.intValue
                else { throw Reader.Refusal.selectionUnreadable }
                flags += flag.intValue
            }
            guard flags == selected.count else { throw Reader.Refusal.selectionUnreadable }
            count += flags
            items.append(contentsOf: children)
        }
        guard count == expected, items.count == inventory.regions.count,
              zip(items, inventory.regions).allSatisfy({ CFEqual($0, $1.item) })
        else { throw Reader.Refusal.selectionUnreadable }
        guard matches else { return .mismatch }
        return uncertain ? .observationOnly : .complete
    }

    // Only a single page on both axes rules out another virtualized row
    // or region sharing the displayed path. Scrollable views stay unbound.
    private static func singlePage(
        content: AXUIElement, headers: [AXUIElement], window: AXUIElement, runtime: AXLogicProElements.Runtime
    ) -> Bool {
        let ax = runtime.ax
        func parent(_ element: AXUIElement) -> AXUIElement? {
            AXHelpers.getAttribute(element, kAXParentAttribute, runtime: ax)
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
              case .success(let controls) = AXHelpers.childrenResult(right, runtime: ax),
              controls.filter({ CFEqual($0, content) }).count == 1
        else { return false }
        var axes = Set<String>()
        for bar in controls where !CFEqual(bar, content) {
            guard let role = AXHelpers.getRole(bar, runtime: ax) else { return false }
            guard role == kAXScrollBarRole as String else { continue }
            guard let owner: AXUIElement = AXHelpers.getAttribute(bar, kAXWindowAttribute, runtime: ax),
                  CFEqual(owner, window), let container = parent(bar), CFEqual(container, right),
                  let orientation: String = AXHelpers.getAttribute(bar, kAXOrientationAttribute, runtime: ax),
                  axes.insert(orientation).inserted,
                  let enabled: NSNumber = AXHelpers.getAttribute(bar, kAXEnabledAttribute, runtime: ax), enabled == 0,
                  let value: NSNumber = AXHelpers.getAttribute(bar, kAXValueAttribute, runtime: ax),
                  value == 0 || value == 1 else { return false }
        }
        return axes == [kAXHorizontalOrientationValue as String, kAXVerticalOrientationValue as String]
    }

    // A selected track can differ from the region's track. Follow the region's owner and
    // corroborate its complete track description against the rail, independently of geometry.
    private static func bind(
        region: Reader.RegionIdentity, inventory: AccessibilityChannel.RegionEnumerationResult,
        headers: [AXUIElement], rail: [String], lanes: [AXUIElement], coverage: LaneCoverage,
        window: AXUIElement, content: AXUIElement,
        document: String, runtime: AXLogicProElements.Runtime
    ) -> Self? {
        let ax = runtime.ax
        guard inventory.coversWholePopulation, inventory.nonRegionCount == 0,
              inventory.layoutItemCount == inventory.regions.count,
              headers.count == inventory.trackHeaderCount, headers.indices.contains(region.trackIndex),
              !region.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              region.kind == "midi", region.startBar > 0, region.endBar >= region.startBar,
              inventory.regions.allSatisfy({ !$0.info.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return nil }
        let candidates = inventory.regions.filter { $0.info.name == region.name }
        guard candidates.count == 1, let entry = candidates.first,
              AXLocalePolicy.regionKindMidi.containsAny(in: (entry.info.rawHelp ?? "").lowercased()),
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
              let flag: NSNumber = AXHelpers.getAttribute(entry.item, kAXSelectedAttribute, runtime: ax), flag == 1,
              let title = AXHelpers.getDescription(area, runtime: ax), !title.isEmpty,
              case .success(let children) = AXHelpers.childrenResult(area, runtime: ax),
              let ordinal = children.firstIndex(where: { CFEqual($0, entry.item) })
        else { return nil }

        guard rail.filter({ $0 == title }).count == 1, rail[region.trackIndex] == title else { return nil }
        return Self(window: window, document: document, header: headers[region.trackIndex],
                    area: area, item: entry.item, region: region, ordinal: ordinal,
                    populationProven: coverage == .complete && AXLogicProElements.hiddenTrackViewRead(
                        headers: headers, in: window, runtime: runtime
                    )?.shown == true && singlePage(content: content, headers: headers, window: window, runtime: runtime))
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
