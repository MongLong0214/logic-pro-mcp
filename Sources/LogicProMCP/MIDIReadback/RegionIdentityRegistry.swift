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
    private let allTracksShown: Bool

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
        guard let target = original, renewed != nil, target.allTracksShown,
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
              case .success(let inventory) = AccessibilityChannel.enumerateRegionItems(
                runtime: runtime, requiringCompleteTraversal: true, in: window
              ),
              let selection = AccessibilityChannel.selectedRegionObservation(from: inventory, runtime: runtime.ax)
        else { throw Reader.Refusal.selectionUnreadable }
        guard selection.scopeComplete, selection.selected.count == 1, let region = selection.selected.first
        else { return (selection, nil) }

        guard let document: String = AXHelpers.getAttribute(window, kAXDocumentAttribute, runtime: runtime.ax),
              let url = URL(string: document), url.isFileURL, !url.path.isEmpty,
              case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime),
              let binding = bind(region: region, inventory: inventory, headers: headers, window: window,
                                 document: document, runtime: runtime)
        else { throw Reader.Refusal.regionBindingUnavailable }
        return (selection, binding)
    }

    // A selected track can differ from the region's track. Follow the region's owner and
    // corroborate its complete track description against the rail, independently of geometry.
    private static func bind(
        region: Reader.RegionIdentity, inventory: AccessibilityChannel.RegionEnumerationResult,
        headers: [AXUIElement], window: AXUIElement, document: String, runtime: AXLogicProElements.Runtime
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
              let content: AXUIElement = AXHelpers.getAttribute(area, kAXParentAttribute, runtime: ax),
              AXLocalePolicy.trackContentExplicit.containsNormalized(AXHelpers.getDescription(content, runtime: ax) ?? ""),
              let owner: AXUIElement = AXHelpers.getAttribute(content, kAXWindowAttribute, runtime: ax),
              CFEqual(owner, window),
              case .success(let areas) = AXHelpers.childrenResult(content, runtime: ax),
              areas.filter({ CFEqual($0, area) }).count == 1,
              let title = AXHelpers.getDescription(area, runtime: ax), !title.isEmpty,
              case .success(let children) = AXHelpers.childrenResult(area, runtime: ax),
              let ordinal = children.firstIndex(where: { CFEqual($0, entry.item) })
        else { return nil }

        var labels: [String] = []
        var aggregate: [AXUIElement] = []
        var directItems: [AXUIElement] = []
        for lane in areas {
            guard AXHelpers.getRole(lane, runtime: ax) == kAXLayoutAreaRole as String,
                  let selected: [AXUIElement] = AXHelpers.getAttribute(lane, kAXSelectedChildrenAttribute, runtime: ax)
            else { return nil }
            let items: [AXUIElement]
            switch AXHelpers.childrenResult(lane, runtime: ax) {
            case .success(let children):
                items = children
            case .failure(let error) where error == .init(raw: AXError.noValue.rawValue)
                && selected.isEmpty && !CFEqual(lane, area):
                // Empty lanes report no value. The independent census and rail still have to agree.
                items = []
            case .failure:
                return nil
            }
            aggregate.append(contentsOf: selected)
            directItems.append(contentsOf: items)
            if let label = AXHelpers.getDescription(lane, runtime: ax), !label.isEmpty {
                labels.append(label)
            } else if !items.isEmpty || !selected.isEmpty {
                return nil
            }
            if CFEqual(lane, area) {
                guard selected.count == 1, CFEqual(selected[0], entry.item) else { return nil }
            }
        }
        let rail = headers.compactMap { AXHelpers.getDescription($0, runtime: ax) }
        guard directItems.count == inventory.regions.count,
              zip(directItems, inventory.regions).allSatisfy({ item, region in CFEqual(item, region.item) }),
              aggregate.count == 1, rail.count == headers.count, labels == rail,
              rail.filter({ $0 == title }).count == 1, rail[region.trackIndex] == title else { return nil }
        return Self(window: window, document: document, header: headers[region.trackIndex],
                    area: area, item: entry.item, region: region, ordinal: ordinal,
                    allTracksShown: AXLogicProElements.hiddenTrackViewRead(
                        headers: headers, in: window, runtime: runtime
                    )?.shown == true)
    }

    func matches(window current: AXUIElement, path: String, runtime: AXHelpers.Runtime) -> Bool {
        guard CFEqual(window, current),
              let url: String = AXHelpers.getAttribute(current, kAXDocumentAttribute, runtime: runtime),
              url.utf8.elementsEqual(document.utf8), path.utf8.elementsEqual(region.name.utf8),
              let selected: [AXUIElement] = AXHelpers.getAttribute(area, kAXSelectedChildrenAttribute, runtime: runtime),
              selected.count == 1, CFEqual(selected[0], item),
              let flag: NSNumber = AXHelpers.getAttribute(item, kAXSelectedAttribute, runtime: runtime)
        else { return false }
        return flag == 1
    }

    private func sameTarget(as other: Self) -> Bool {
        CFEqual(window, other.window) && document.utf8.elementsEqual(other.document.utf8)
            && CFEqual(header, other.header) && CFEqual(area, other.area) && CFEqual(item, other.item)
            && region == other.region && ordinal == other.ordinal && allTracksShown == other.allTracksShown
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
