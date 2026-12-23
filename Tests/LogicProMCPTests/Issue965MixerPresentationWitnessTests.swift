@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Suite("#965 bound Mixer presentation witnesses", .serialized)
struct Issue965MixerPresentationWitnessTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }
    private final class StopRead: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var later = 0
        func observe(stop: Bool) { lock.withLock { if stopped { later += 1 }; if stop { stopped = true } } }
        var isStopped: Bool { lock.withLock { stopped } }
        var laterReads: Int { lock.withLock { later } }
    }

    private struct Fixture {
        let builder = FakeAXRuntimeBuilder()
        let app: AXUIElement
        let window: AXUIElement
        let owner: AXUIElement
        let toolbar: AXUIElement
        let modes: AXUIElement
        let filters: AXUIElement
        let layout: AXUIElement
        let modeControls: [AXUIElement]
        let filterControls: [AXUIElement]

        init(korean: Bool = false) {
            app = builder.element(965_950)
            window = builder.element(965_951)
            owner = builder.element(965_952)
            toolbar = builder.element(965_953)
            modes = builder.element(965_954)
            filters = builder.element(965_955)
            layout = builder.element(965_956)
            let elements = builder
            modeControls = (0..<3).map { elements.element(965_960 + $0) }
            filterControls = (0..<8).map { elements.element(965_970 + $0) }
            builder.setRole(window, kAXWindowRole as String)
            builder.setAttribute(window, kAXTitleAttribute as String, "Session - Tracks")
            builder.setAttribute(app, kAXMainWindowAttribute as String, window)
            for node in [owner, toolbar] {
                builder.setRole(node, kAXGroupRole as String)
                builder.setAttribute(node, kAXDescriptionAttribute as String, korean ? "믹서" : "Mixer")
            }
            builder.setRole(modes, kAXRadioGroupRole as String)
            builder.setRole(filters, kAXGroupRole as String)
            builder.setRole(layout, "AXLayoutArea")
            builder.setAttribute(layout, kAXDescriptionAttribute as String, korean ? "믹서" : "Mixer")
            let modeNames = korean ? ["단일", "트랙", "모두"] : ["Single", "Tracks", "All"]
            let filterNames = korean
                ? ["오디오", "악기", "Aux", "버스", "입력", "출력", "마스터/VCA", "MIDI"]
                : ["Audio", "Inst", "Aux", "Bus", "Input", "Output", "Master/VCA", "MIDI"]
            for (index, node) in modeControls.enumerated() {
                builder.setRole(node, kAXRadioButtonRole as String)
                builder.setAttribute(node, kAXDescriptionAttribute as String, modeNames[index])
                builder.setAttribute(node, kAXValueAttribute as String, index == 2 ? 1 : 0)
                builder.setChildren(node, [])
            }
            for (index, node) in filterControls.enumerated() {
                builder.setRole(node, kAXCheckBoxRole as String)
                builder.setAttribute(node, kAXDescriptionAttribute as String, filterNames[index])
                builder.setAttribute(node, kAXValueAttribute as String, 1)
                builder.setChildren(node, [])
            }
            builder.setChildren(modes, modeControls)
            builder.setChildren(filters, filterControls)
            builder.setChildren(toolbar, [modes, filters])
            let strip = builder.element(965_980)
            builder.setRole(strip, kAXLayoutItemRole as String)
            builder.setChildren(strip, [])
            builder.setChildren(layout, [strip])
            builder.setChildren(owner, [toolbar, layout])
            builder.setChildren(window, [owner])
        }
    }

    private func batchedCensusRuntime(
        _ fixture: Fixture, batches: Counter, singles: Counter, help: Counter,
        fault: String = "", stopped: StopRead? = nil, childReads: Counter? = nil,
        noncandidateHelp: Counter? = nil, beforeChildren: (@Sendable (AXUIElement) -> Void)? = nil
    ) -> AXLogicProElements.Runtime {
        let base = fixture.builder.makeAXRuntime(appElement: fixture.app)
        let attributes = [kAXRoleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute,
            kAXTitleAttribute, kAXChildrenAttribute] as [String]
        let ax = AXHelpers.Runtime(axApp: base.axApp,
            attributeValue: base.attributeValue, attributeIsSettable: base.attributeIsSettable,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            actionNames: base.actionNames, actionNamesResult: base.actionNamesResult,
            childrenResult: { element in
                beforeChildren?(element)
                _ = childReads?.next()
                return base.childrenResult!(element)
            },
            attributeValueResult: { element, attribute in
                if attributes.contains(attribute) { _ = singles.next() }
                if attribute == kAXHelpAttribute as String { _ = help.next() }
                if attribute == kAXHelpAttribute as String,
                   CFEqual(element, fixture.modes) || CFEqual(element, fixture.filters) {
                    _ = noncandidateHelp?.next()
                }
                if fault == "help_changes_children", CFEqual(element, fixture.layout),
                   attribute == kAXHelpAttribute as String {
                    fixture.builder.setChildren(fixture.layout, [])
                }
                return base.attributeValueResult!(element, attribute)
            }, attributeValuesResult: { element, requested in
                _ = batches.next()
                // #1677 review: the role is batched alone first, then the other four, so a table
                // is never asked for its children. Help still never rides in a batch.
                #expect(requested == [kAXRoleAttribute as String] || requested == Array(attributes.dropFirst()),
                    "Help must remain a separately guarded read")
                if fault == "cancel" || fault == "null" {
                    if fault == "cancel" { stopped?.observe(stop: true) }
                    // Null would require individual status reads without a cutoff.
                    return .success(requested.map { _ in NSNull() })
                }
                if CFEqual(element, fixture.window), fault == "failed" {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                if CFEqual(element, fixture.window), fault == "short" { return .success([]) }
                return .success(requested.enumerated().map { index, attribute in
                    if attribute == kAXChildrenAttribute as String {
                        if CFEqual(element, fixture.window) {
                            if fault == "malformed_children" { return "not children" as NSString }
                            if fault == "mixed_children" { return [NSNumber(value: 1)] as NSArray }
                            if fault == "unreadable_children" {
                                var error = AXError.cannotComplete
                                return AXValueCreate(.axError, &error)!
                            }
                        }
                        switch base.childrenResult!(element) {
                        case .success(let children): return children as AnyObject
                        case .failure(let status):
                            var error = AXError(rawValue: status.raw)!
                            return AXValueCreate(.axError, &error)!
                        }
                    }
                    if CFEqual(element, fixture.window), fault == "malformed", index == 0 {
                        return NSNumber(value: 1)
                    }
                    switch base.attributeValueResult!(element, attribute) {
                    case .success(let value?): return value
                    case .success(nil):
                        var error = AXError.attributeUnsupported
                        return AXValueCreate(.axError, &error)!
                    case .failure(let status):
                        var error = AXError(rawValue: status.raw)!
                        return AXValueCreate(.axError, &error)!
                    }
                })
            })
        return .init(logicProPID: { 4242 }, ax: ax,
                     executeAppleScript: { _ in .error("fixture forbids scripts") })
    }

    @Test func freshMixerMetadataIncludesInitialChildrenWithoutSkippingPostHelpCensus() throws {
        let fixture = Fixture(), batches = Counter(), singles = Counter(), help = Counter(), childReads = Counter(), noncandidateHelp = Counter()
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help,
                childReads: childReads, noncandidateHelp: noncandidateHelp), requiresCompleteAbsence: true)
        #expect(CFEqual(try #require(result.binding).mixer, fixture.layout))
        #expect(childReads.count == help.count + fixture.modeControls.count + fixture.filterControls.count,
            "Performed Help keeps its deciding census; observed control leaves also require a typed child read")
        #expect(noncandidateHelp.count == 0)
        #expect(batches.count > help.count)
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test(arguments: ["malformed_children", "mixed_children", "unreadable_children"])
    func anInvalidInitialChildBatchCannotCertifyMixerAbsence(fault: String) throws {
        let fixture = Fixture(), batches = Counter(), singles = Counter(), help = Counter()
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help, fault: fault),
            requiresCompleteAbsence: true)
        if case .childrenUnread = result.lookup {} else { Issue.record("Unobserved children became complete absence") }
        #expect(result.binding == nil)
        // The window's role batch and its metadata batch, then nothing below it (#1677 review split).
        #expect(batches.count == 2)
    }

    @Test func batchedInitialChildrenCannotSurviveAChangingInspectorHelpRead() throws {
        let fixture = Fixture(), batches = Counter(), singles = Counter(), help = Counter()
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help,
                fault: "help_changes_children"), requiresCompleteAbsence: true)
        #expect(result.binding == nil, "Performed Help still requires its independently fresh deciding census")
    }

    @Test(arguments: [false, true])
    func heldPhysicalStripMembershipUsesTheExistingFreshCensusWithoutChangingOrdinaryDiscovery(korean: Bool) throws {
        let fixture = Fixture(korean: korean), batches = Counter(), singles = Counter(), help = Counter()
        fixture.builder.setAttribute(fixture.app, kAXWindowsAttribute as String, [fixture.window])
        fixture.builder.setAttribute(fixture.window, kAXDocumentAttribute as String, "file:///tmp/HeldMixer.logicx")
        let runtime = batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help)
        guard case .found(let ordinary) = AXLogicProElements.mixerAreaLookup(in: fixture.window, runtime: runtime) else {
            Issue.record("The ordinary legacy discovery must still find the fixture"); return
        }
        #expect(CFEqual(ordinary, fixture.layout))
        #expect(batches.count == 0, "ordinary discovery retains its existing individual reader")
        let strip = try #require(AXHelpers.getChildren(fixture.layout, runtime: runtime.ax).first)
        let source = AXMixerStripBinding.Binding(window: fixture.window, mixer: fixture.layout,
            strip: strip, document: "file:///tmp/HeldMixer.logicx")
        #expect(source.currentIndex(runtime: runtime) == 0)
        #expect(batches.count > 0, "held physical membership uses the already qualified fresh non-Help census")
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func strictMixerCensusUsesFreshNonHelpBatchesWithoutChangingItsWinner(korean: Bool) throws {
        let fixture = Fixture(korean: korean), batches = Counter(), singles = Counter(), help = Counter()
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help),
            requiresCompleteAbsence: true)
        let binding = try #require(result.binding)
        #expect(CFEqual(binding.mixer, fixture.layout))
        #expect(batches.count > 0)
        #expect(singles.count == 0, "the five deciding non-Help attributes use one fresh native call per node")
        #expect(help.count < batches.count, "Only possible Mixer/Inspector subtrees need separately guarded Help")
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test(arguments: ["failed", "short", "malformed"])
    func aFailedOrMalformedCensusBatchCannotCertifyMixerAbsence(fault: String) throws {
        let fixture = Fixture(), batches = Counter(), singles = Counter(), help = Counter()
        fixture.builder.setChildren(fixture.window, [])
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help, fault: fault),
            requiresCompleteAbsence: true)
        if case .childrenUnread = result.lookup {} else { Issue.record("a failed/malformed batch became observed absence") }
        #expect(result.binding == nil)
        #expect(batches.count == 1 && singles.count == 0)
    }

    @Test(arguments: [false, true], ["button", "indicator", "slider", "text"])
    func aCompletelyReadNoncandidateLeafNeedsNoInspectorHelp(bulk: Bool, childShape: String) throws {
        let fixture = Fixture(), batches = Counter(), singles = Counter(), help = Counter(), leafHelp = Counter()
        let leaf = fixture.builder.element(966_130)
        fixture.builder.setRole(leaf, childShape != "button" ? kAXSliderRole as String : kAXButtonRole as String)
        fixture.builder.setChildren(leaf, [])
        if childShape != "button" {
            let indicator = fixture.builder.element(966_132)
            let role = childShape == "slider" ? kAXSliderRole as String
                : childShape == "text" ? kAXStaticTextRole as String : kAXValueIndicatorRole as String
            fixture.builder.setRole(indicator, role)
            fixture.builder.setChildren(indicator, [])
            fixture.builder.setChildren(leaf, [indicator])
        }
        fixture.builder.setChildren(fixture.window, [fixture.owner, leaf])
        let base = bulk ? batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help)
            : fixture.builder.makeLogicRuntime(appElement: fixture.app)
        let ax = base.ax
        let observedAX = AXHelpers.Runtime(axApp: ax.axApp, attributeValue: ax.attributeValue,
            attributeIsSettable: ax.attributeIsSettable, setAttributeValue: ax.setAttributeValue,
            children: ax.children, performAction: ax.performAction, childCount: ax.childCount,
            actionNames: ax.actionNames, actionNamesResult: ax.actionNamesResult, childrenResult: ax.childrenResult,
            attributeValueResult: { element, attribute in
                if CFEqual(element, leaf), attribute == kAXHelpAttribute as String { _ = leafHelp.next() }
                return ax.attributeValueResult!(element, attribute)
            }, attributeValuesResult: ax.attributeValuesResult)
        let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: observedAX,
            executeAppleScript: { _ in .error("fixture forbids scripts") })
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window, runtime: runtime,
            requiresCompleteAbsence: true)
        #expect(CFEqual(try #require(result.binding).mixer, fixture.layout))
        #expect(leafHelp.count == 0, "An observed childless noncandidate cannot contain a Mixer or Inspector subtree")
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test(arguments: ["group", "nonleaf", "slider_nonleaf", "text_nonleaf",
                      "unknown_role", "unread_children", "first_unread_children"])
    func aScalarWithUnobservedOrNonleafChildrenRetainsInspectorHelp(fault: String) throws {
        let fixture = Fixture(), help = Counter(), childReads = Counter()
        let slider = fixture.builder.element(966_133)
        let child = fixture.builder.element(966_134)
        fixture.builder.setRole(slider, kAXSliderRole as String)
        fixture.builder.setAttribute(slider, kAXHelpAttribute as String, "Inspector")
        fixture.builder.setChildren(slider, [child])
        if fault != "unknown_role" {
            let role = fault == "group" ? kAXGroupRole as String
                : fault == "slider_nonleaf" ? kAXSliderRole as String
                : fault == "text_nonleaf" ? kAXStaticTextRole as String : kAXValueIndicatorRole as String
            fixture.builder.setRole(child, role)
        }
        fixture.builder.setChildren(child, fault == "group" || fault.hasSuffix("nonleaf") ? [fixture.owner] : [])
        fixture.builder.setChildren(fixture.window, [slider])
        let runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app,
            attributeValueResultHandler: { element, attribute in
                if CFEqual(element, slider), attribute == kAXHelpAttribute as String { _ = help.next() }
                return nil
            }, childrenResultHandler: { element in
                guard CFEqual(element, child), fault.contains("unread_children") else { return nil }
                let attempt = childReads.next()
                if fault == "unread_children" || attempt == 1 {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: runtime, requiresCompleteAbsence: true)
        #expect(result.binding == nil, "Scalar Help must still exclude a real Inspector subtree")
        #expect(help.count > 0, "Unknown or nonleaf scalar children are not permission to omit Help")
        if fault == "unknown_role" || fault.contains("unread_children") {
            if case .childrenUnread = result.lookup {} else { Issue.record("An unobserved child became complete absence") }
        }
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func aChangingLeafCannotTurnAnInspectorParentIntoAMixer(batched: Bool, handle: Bool) throws {
        try changingLeafCannotQualifyItsParent(batched: batched, handle: handle)
    }

    /// Tracks-only inspection reads with Help suppressed. The parent's Inspector
    /// context is then unknown, so only consistent strip evidence can qualify it.
    @Test(arguments: [false, true], [false, true])
    func aChangingLeafCannotTurnAnUnreadInspectorParentIntoAMixer(batched: Bool, handle: Bool) throws {
        try AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { false })) {
            try changingLeafCannotQualifyItsParent(batched: batched, handle: handle)
        }
    }

    /// A slider read as a control and then as a strip contradicts itself. Its parent
    /// is withdrawn, while an independent, consistently read Mixer is still found.
    @Test(arguments: [false, true], [false, true])
    func aChangingSliderWithdrawsOnlyItsOwnParent(batched: Bool, helpReadable: Bool) throws {
        let fixture = Fixture(), batches = Counter()
        let slider = fixture.builder.element(966_140), indicator = fixture.builder.element(966_141)
        let item = fixture.builder.element(966_142)
        let mixer = fixture.builder.element(966_143), strip = fixture.builder.element(966_144)
        fixture.builder.setAttribute(fixture.layout, kAXHelpAttribute as String, "Inspector")
        fixture.builder.setRole(slider, kAXSliderRole as String)
        fixture.builder.setRole(indicator, kAXValueIndicatorRole as String)
        fixture.builder.setChildren(indicator, [])
        fixture.builder.setChildren(slider, [indicator])
        for element in [item, strip] {
            fixture.builder.setRole(element, kAXLayoutItemRole as String)
            fixture.builder.setChildren(element, [])
        }
        fixture.builder.setChildren(fixture.layout, [slider, item])
        fixture.builder.setRole(mixer, "AXLayoutArea")
        fixture.builder.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
        fixture.builder.setChildren(mixer, [strip])
        fixture.builder.setChildren(fixture.window, [fixture.layout, mixer])
        // Reading the slider's leaf readout turns the slider itself into a strip.
        let changeRole: @Sendable (AXUIElement) -> Void = { element in
            if CFEqual(element, indicator) { fixture.builder.setRole(slider, kAXLayoutItemRole as String) }
        }
        let runtime = batched
            ? batchedCensusRuntime(fixture, batches: batches, singles: Counter(), help: Counter(), beforeChildren: changeRole)
            : fixture.builder.makeLogicRuntime(appElement: fixture.app, childrenResultHandler: { element in
                changeRole(element)
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        let result = try AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: helpReadable, stop: { false })) {
            try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window, runtime: runtime, requiresCompleteAbsence: true)
        }
        let binding = try #require(result.binding, "An independent, consistently read Mixer is still found")
        #expect(CFEqual(binding.mixer, mixer), "Only the consistently read Mixer qualifies")
        if batched { #expect(batches.count > 0) }
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    private func changingLeafCannotQualifyItsParent(batched: Bool, handle: Bool) throws {
        let fixture = Fixture(), reads = Counter(), batches = Counter()
        let child = fixture.builder.element(966_139)
        fixture.builder.setAttribute(fixture.layout, kAXHelpAttribute as String, "Inspector")
        fixture.builder.setChildren(fixture.window, [fixture.layout])
        fixture.builder.setChildren(fixture.layout, [child])
        fixture.builder.setRole(child, (handle ? kAXHandleRole : kAXButtonRole) as String)
        fixture.builder.setChildren(child, [])
        let changeRole: @Sendable (AXUIElement) -> Void = { element in
            if CFEqual(element, child), reads.next() == 1 {
                fixture.builder.setRole(child, kAXLayoutItemRole as String)
            }
        }
        let runtime: AXLogicProElements.Runtime
        if batched {
            runtime = batchedCensusRuntime(fixture, batches: batches, singles: Counter(), help: Counter(),
                                           beforeChildren: changeRole)
        } else {
            runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app, childrenResultHandler: { element in
                changeRole(element)
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        }
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: runtime, requiresCompleteAbsence: true)
        #expect(result.binding == nil)
        if case .found = result.lookup { Issue.record("The Inspector is not a Mixer") }
        #expect(reads.count > 0)
        if batched { #expect(batches.count > 0) }
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test func aChangedControlLeafCannotHideAMixerUnderSkippedInspectorHelp() throws {
        let fixture = Fixture(), reads = Counter()
        let slider = fixture.builder.element(966_135)
        let child = fixture.builder.element(966_136)
        fixture.builder.setRole(slider, kAXSliderRole as String)
        fixture.builder.setChildren(slider, [child])
        fixture.builder.setRole(child, kAXValueIndicatorRole as String)
        fixture.builder.setChildren(child, [])
        fixture.builder.setAttribute(fixture.window, kAXHelpAttribute as String, "Inspector")
        fixture.builder.setChildren(fixture.window, [slider])
        let runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app,
            childrenResultHandler: { element in
                guard CFEqual(element, child) else { return nil }
                if reads.next() == 1 {
                    // The first qualification observed a leaf control, but the
                    // deciding recursive census sees a real legacy candidate.
                    fixture.builder.setRole(child, kAXGroupRole as String)
                    fixture.builder.setAttribute(child, kAXIdentifierAttribute as String, "Mixer")
                }
                return .success([])
            }, setAttributeHandler: nil, performActionHandler: nil)
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: runtime, requiresCompleteAbsence: true)
        #expect(result.binding == nil, "A changed leaf cannot renew the earlier Inspector-Help omission")
        if case .childrenUnread = result.lookup {} else { Issue.record("Changed control roles must make the skipped context unverified") }
        #expect(reads.count > 0)
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test func anEmptyLegacyCandidateStillReadsInspectorHelp() throws {
        let fixture = Fixture()
        let legacy = fixture.builder.element(966_131)
        fixture.builder.setRole(legacy, kAXGroupRole as String)
        fixture.builder.setAttribute(legacy, kAXIdentifierAttribute as String, "Mixer")
        fixture.builder.setAttribute(legacy, kAXHelpAttribute as String, "Inspector")
        fixture.builder.setChildren(legacy, [])
        fixture.builder.setChildren(fixture.window, [legacy, fixture.owner])
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: fixture.builder.makeLogicRuntime(appElement: fixture.app), requiresCompleteAbsence: true)
        #expect(CFEqual(try #require(result.binding).mixer, fixture.layout), "Skipping a leaf must not admit an empty Inspector legacy candidate")
    }

    @Test func remainingInspectorHelpCannotPublishEarlierCandidateChildren() throws {
        let fixture = Fixture()
        let runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app,
            attributeValueResultHandler: { element, attribute in
                if CFEqual(element, fixture.layout), attribute == kAXHelpAttribute as String {
                    fixture.builder.setChildren(fixture.layout, [])
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
            runtime: runtime, requiresCompleteAbsence: true)
        #expect(result.binding == nil, "A candidate's deciding child census must still follow its performed Help read")
    }

    @Test func censusBatchCutoffStopsNullFallbackAndHelpBeforeAnotherAXRead() throws {
        enum Stop: Error { case requested }
        let fixture = Fixture(), batches = Counter(), singles = Counter(), help = Counter(), stopped = StopRead()
        do {
            _ = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
                runtime: batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help,
                                              fault: "cancel", stopped: stopped),
                requiresCompleteAbsence: true, checking: {
                    if stopped.isStopped { throw Stop.requested }
                })
            Issue.record("the actual batch cutoff did not propagate")
        } catch Stop.requested {}
        #expect(batches.count == 1)
        #expect(singles.count == 0 && help.count == 0)
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test func oneCheckedCutoffCannotResumeLaterNullStatusReadsInTheSameBatch() throws {
        enum Stop: Error { case requested }
        let fixture = Fixture(), batches = Counter(), singles = Counter(), help = Counter(), cutoffs = Counter()
        do {
            _ = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window,
                runtime: batchedCensusRuntime(fixture, batches: batches, singles: singles, help: help, fault: "null"),
                requiresCompleteAbsence: true, checking: {
                    // A one-shot throwing observer must end this acquisition,
                    // even if later calls would return normally.
                    if singles.count > 0, cutoffs.next() == 1 { throw Stop.requested }
                })
            Issue.record("the actual checked cutoff did not propagate")
        } catch Stop.requested {}
        #expect(batches.count == 1)
        #expect(singles.count == 1, "only the first status fallback precedes the cutoff")
        #expect(help.count == 0)
        #expect(cutoffs.count == 1, "a rejected acquisition cannot ask to reacquire authority")
    }

    private func inspect(
        _ fixture: Fixture,
        attributes: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXHelpers.AXStatusError>?)? = nil,
        rawAttributes: (@Sendable (AXUIElement, String) -> AnyObject??)? = nil,
        children: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError>?)? = nil,
        keyboardFocus: @escaping @Sendable () -> AccessibilityChannel.LogicKeyboardFocus = { .notTextEditing },
        gate: LogicMutationGate = LogicMutationGate(),
        expectSuccess: Bool = true
    ) async throws -> [String: Any] {
        let channel = AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true },
            logicRuntime: fixture.builder.makeLogicRuntime(
                appElement: fixture.app, attributeValueHandler: rawAttributes,
                attributeValueResultHandler: attributes,
                childrenResultHandler: children,
                setAttributeHandler: nil, performActionHandler: nil,
                executeAppleScript: { _ in .error("fixture forbids AppleScript") }
            )
        ))
        let cache = StateCache()
        let dependencies = HandlerDependencies(
            router: ChannelRouter(), cache: cache, targetRegistry: TargetRegistry(),
            poller: StatePoller(axChannel: channel, cache: cache,
                               runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable,
                                              keyboardFocus: keyboardFocus)),
            dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
            liveTrackNames: { [:] }, projectFileReader: .unavailable,
            verifiedGate: VerifiedOpGate()
        )
        let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
        let params: [String: Value] = ["domains": .array([.string("strips")])]
        let result = await LogicProServer.runWithDeadline(
            tool: "logic_project", command: "inspect_session", commandParams: params, mutationGate: gate
        ) { await handler(dependencies, params) }
        let isError = result.isError ?? false
        if expectSuccess { #expect(!isError) }
        else { #expect(isError) }
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
        return try #require(sharedJSONObject(sharedToolText(result)))
    }

    @Test(arguments: [false, true])
    func ownAllAndEightEnabledFiltersAreReportedWithoutWholeCoverage(korean: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let body = try await inspect(Fixture(korean: korean))
            let strips = try #require(body["strips"] as? [String: Any])
            #expect(strips["coverage"] as? String == "partial")
            let reasons = try #require(strips["reasons"] as? [String])
            #expect(reasons.contains("count_is_the_only_end_witness"))
            #expect(!reasons.contains("mixer_filters_unread"))
            let witnesses = try #require(strips["witnesses"] as? [String: Any])
            let presentation = try #require(witnesses["presentation"] as? [String: Any])
            #expect(presentation["mode"] as? String == "all")
            let filters = try #require(presentation["type_filters"] as? [String: Bool])
            #expect(filters.count == 8 && filters.values.allSatisfy { $0 })
        }
    }

    @Test func sameStripCountDoesNotHideFilterDrift() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let counter = Counter()
            let body = try await inspect(fixture, attributes: { element, attribute in
                guard CFEqual(element, fixture.filterControls[0]), attribute == kAXValueAttribute as String else { return nil }
                return .success(NSNumber(value: counter.next() % 2))
            })
            let strips = try #require(body["strips"] as? [String: Any])
            #expect(strips["coverage"] as? String == "unstable")
            let reasons = try #require(strips["reasons"] as? [String])
            #expect(reasons.contains("live_population_moved"))
        }
    }

    @Test(arguments: ["tracks", "disabled_type"])
    func knownRestrictedPresentationReportsFilteringNotAnUnreadFilter(restriction: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            if restriction == "tracks" {
                fixture.builder.setAttribute(fixture.modeControls[2], kAXValueAttribute as String, 0)
                fixture.builder.setAttribute(fixture.modeControls[1], kAXValueAttribute as String, 1)
            } else { fixture.builder.setAttribute(fixture.filterControls[0], kAXValueAttribute as String, 0) }
            let body = try await inspect(fixture)
            let strips = try #require(body["strips"] as? [String: Any])
            #expect(strips["coverage"] as? String == "partial")
            let reasons = try #require(strips["reasons"] as? [String])
            #expect(reasons.contains("mixer_presentation_filtered"))
            #expect(reasons.contains("count_is_the_only_end_witness"))
            #expect(!reasons.contains("mixer_filters_unread"))
        }
    }

    @Test(arguments: ["missing", "duplicate", "wrong_role", "nonbinary", "string_value", "two_selected", "wrong_sibling"])
    func invalidModeAuthorityStaysUnknown(defect: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            switch defect {
            case "missing": fixture.builder.setChildren(fixture.modes, Array(fixture.modeControls.dropLast()))
            case "duplicate": fixture.builder.setChildren(fixture.modes, fixture.modeControls + [fixture.modeControls[0]])
            case "wrong_role": fixture.builder.setRole(fixture.modeControls[0], kAXCheckBoxRole as String)
            case "nonbinary": fixture.builder.setAttribute(fixture.modeControls[2], kAXValueAttribute as String, 0.9)
            case "string_value": fixture.builder.setAttribute(fixture.modeControls[2], kAXValueAttribute as String, "1")
            case "two_selected": fixture.builder.setAttribute(fixture.modeControls[0], kAXValueAttribute as String, 1)
            default:
                fixture.builder.setChildren(fixture.toolbar, [fixture.filters])
                fixture.builder.setChildren(fixture.window, [fixture.owner, fixture.modes])
            }
            let presentation = try await presentation(inspect(fixture))
            #expect(presentation["mode"] is NSNull)
        }
    }

    /// Logic 13.0: the toolbar ends with two radio buttons for the strips' width that have no description (LB-162).
    @Test(arguments: ["width_buttons", "width_buttons_unread", "wanted_mode_without_description", "wanted_type_without_description"])
    func aControlWithoutADescriptionIsPassedOverUnlessItIsAWantedOne(shape: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let group = fixture.builder.element(965_993), buttons = (0..<2).map { fixture.builder.element(965_994 + $0) }
            fixture.builder.setRole(group, kAXRadioGroupRole as String)
            for (index, button) in buttons.enumerated() {
                fixture.builder.setRole(button, kAXRadioButtonRole as String)
                fixture.builder.setAttribute(button, kAXValueAttribute as String, index == 0 ? 1 : 0)
                fixture.builder.setChildren(button, [])
            }
            fixture.builder.setChildren(group, buttons)
            fixture.builder.setChildren(fixture.toolbar, [fixture.modes, fixture.filters, group])
            if shape == "wanted_mode_without_description" { fixture.builder.removeAttribute(fixture.modeControls[1], kAXDescriptionAttribute as String) }
            if shape == "wanted_type_without_description" { fixture.builder.removeAttribute(fixture.filterControls[2], kAXDescriptionAttribute as String) }
            let observed = try await presentation(inspect(fixture, attributes: { element, attribute in
                shape == "width_buttons_unread" && CFEqual(element, buttons[0]) && attribute == kAXDescriptionAttribute as String
                    ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
            }))
            let filters = try #require(observed["type_filters"] as? [String: Any])
            switch shape {
            case "width_buttons":
                #expect(observed["mode"] as? String == "all")
                #expect(filters.count == 8)
                for (name, value) in filters {
                    let enabled = try #require(value as? Bool, "\(name)")
                    #expect(enabled, "\(name)")
                }
            case "width_buttons_unread":
                #expect(observed["mode"] is NSNull)
            case "wanted_mode_without_description":
                #expect(observed["mode"] is NSNull)
            default:
                #expect(filters.values.allSatisfy { $0 is NSNull })
            }
        }
    }

    @Test(arguments: ["missing", "duplicate", "wrong_role", "wrong_sibling", "cycle", "duplicate_toolbar"])
    func invalidFilterAuthorityStaysUnknown(defect: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            switch defect {
            case "missing": fixture.builder.setChildren(fixture.filters, Array(fixture.filterControls.dropLast()))
            case "duplicate": fixture.builder.setChildren(fixture.filters, fixture.filterControls + [fixture.filterControls[0]])
            case "wrong_role": fixture.builder.setRole(fixture.filterControls[0], kAXRadioButtonRole as String)
            case "cycle": fixture.builder.setChildren(fixture.filters, fixture.filterControls + [fixture.filters])
            case "duplicate_toolbar":
                let decoy = fixture.builder.element(965_990)
                fixture.builder.setRole(decoy, kAXGroupRole as String)
                fixture.builder.setAttribute(decoy, kAXDescriptionAttribute as String, "Mixer")
                fixture.builder.setChildren(decoy, [])
                fixture.builder.setChildren(fixture.owner, [fixture.toolbar, fixture.layout, decoy])
            default:
                fixture.builder.setChildren(fixture.toolbar, [fixture.modes])
                fixture.builder.setChildren(fixture.window, [fixture.owner, fixture.filters])
            }
            let observed = try await presentation(inspect(fixture))
            let filters = try #require(observed["type_filters"] as? [String: Any])
            #expect(filters.count == 8 && filters.values.allSatisfy { $0 is NSNull })
        }
    }

    @Test(arguments: ["mode_value", "filter_value", "filter_role", "toolbar_children"])
    func unreadableAXStateIsNotEnabled(defect: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let observed = try await presentation(inspect(fixture, attributes: { element, attribute in
                let target = defect == "mode_value" ? fixture.modeControls[2] : fixture.filterControls[0]
                let name = defect == "filter_role" ? kAXRoleAttribute : kAXValueAttribute
                guard CFEqual(element, target), attribute == name else { return nil }
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }, children: { element in
                defect == "toolbar_children" && CFEqual(element, fixture.toolbar)
                    ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
            }))
            if defect == "mode_value" { #expect(observed["mode"] is NSNull) }
            else {
                let filters = try #require(observed["type_filters"] as? [String: Any])
                #expect(filters["audio"] is NSNull)
            }
        }
    }

    @Test func inspectorControlsCannotSupplyMissingOwnFilters() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let inspector = fixture.builder.element(965_991)
            fixture.builder.setRole(inspector, kAXGroupRole as String)
            fixture.builder.setAttribute(inspector, kAXDescriptionAttribute as String, "Inspector")
            fixture.builder.setChildren(inspector, [fixture.filters])
            fixture.builder.setChildren(fixture.toolbar, [fixture.modes])
            fixture.builder.setChildren(fixture.window, [inspector, fixture.owner])
            let observed = try await presentation(inspect(fixture))
            let filters = try #require(observed["type_filters"] as? [String: Any])
            #expect(filters.values.allSatisfy { $0 is NSNull })
            #expect(observed["mode"] as? String == "all")
        }
    }

    @Test(arguments: ["failure", "absent"])
    func unreadPossibleToolbarCompetitorPreventsKnownPresentation(status: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let competitor = fixture.builder.element(965_992)
            fixture.builder.setRole(competitor, kAXGroupRole as String)
            fixture.builder.setChildren(competitor, [])
            fixture.builder.setChildren(fixture.owner, [fixture.toolbar, fixture.layout, competitor])
            let observed = try await presentation(inspect(fixture, attributes: { element, attribute in
                guard CFEqual(element, competitor), attribute == kAXDescriptionAttribute as String else { return nil }
                return status == "failure" ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : .success(nil)
            }))
            #expect(observed["mode"] is NSNull)
            let filters = try #require(observed["type_filters"] as? [String: Any])
            #expect(filters.values.allSatisfy { $0 is NSNull })
        }
    }

    @Test func staleInnerElementCannotBorrowAnOwnersToolbar() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let identified = Counter()
            let omitted = Counter()
            let observed = try await presentation(inspect(fixture, attributes: { element, attribute in
                if CFEqual(element, fixture.layout), attribute == kAXHelpAttribute as String { _ = identified.next() }
                return nil
            }, children: { element in
                guard CFEqual(element, fixture.owner) else { return nil }
                // Each discovery sees the inner area, while its presentation read observes
                // that exact edge gone. Old retained inner reads still return the same strips.
                // Unrelated role-only Control Bar census does not consume the deciding fault.
                if omitted.count < identified.count { _ = omitted.next(); return .success([fixture.toolbar]) }
                return .success([fixture.toolbar, fixture.layout])
            }))
            #expect(identified.count >= 2 && omitted.count == identified.count)
            #expect(observed["mode"] is NSNull)
            let filters = try #require(observed["type_filters"] as? [String: Any])
            #expect(filters.values.allSatisfy { $0 is NSNull })
        }
    }

    @Test func cancellationDuringFilterReadStopsLaterControls() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let laterReads = Counter()
            _ = try await inspect(fixture, attributes: { element, attribute in
                if CFEqual(element, fixture.filterControls[0]), attribute == kAXValueAttribute as String {
                    withUnsafeCurrentTask { $0?.cancel() }
                } else if Task.isCancelled { _ = laterReads.next() }
                return nil
            }, expectSuccess: false)
            #expect(laterReads.next() == 1, "no later AX controls may be read after cancellation")
        }
    }

    @Test func cancellationDuringDiscoveryStopsBeforeLaterAXReads() throws {
        enum Stop: Error { case requested }
        let fixture = Fixture()
        let state = StopRead()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, attribute in
                state.observe(stop: CFEqual(element, fixture.owner) && attribute == kAXRoleAttribute as String)
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil,
            executeAppleScript: { _ in .error("fixture forbids AppleScript") }
        )
        do {
            _ = try AXLogicProElements.mixerPopulationAreaLookup(in: fixture.window, runtime: runtime, checking: {
                if state.isStopped { throw Stop.requested }
            })
            Issue.record("discovery did not observe cancellation")
        } catch Stop.requested {}
        #expect(state.laterReads == 0, "legacy ID discovery must share the checked, bounded walk")
    }

    @Test func defaultPollerMixerDiscoveryStopsBeforeLaterAXReads() {
        let fixture = Fixture()
        let state = StopRead()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, attribute in
                state.observe(stop: CFEqual(element, fixture.owner)
                    && attribute == kAXRoleAttribute as String)
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil,
            executeAppleScript: { _ in .error("fixture forbids AppleScript") }
        )

        let result = AccessibilityChannel.defaultGetMixerStates(
            runtime: runtime, stoppingWhen: { state.isStopped }
        )

        #expect(result.states == nil && result.yielded)
        #expect(state.laterReads == 0,
                "the poller must not continue legacy whole-window discovery after its stop signal")
    }

    @Test func defaultPollerFindsShallowMixerBeforeDescendingEarlierUnrelatedTree() {
        let fixture = Fixture()
        let deepBranch = (0..<4).map { fixture.builder.element(966_300 + $0) }
        for node in deepBranch {
            fixture.builder.setRole(node, kAXGroupRole as String)
            fixture.builder.setAttribute(node, kAXDescriptionAttribute as String, "Tracks")
        }
        for (parent, child) in zip(deepBranch, deepBranch.dropFirst()) {
            fixture.builder.setChildren(parent, [child])
        }
        fixture.builder.setChildren(deepBranch.last!, [])
        fixture.builder.setChildren(fixture.window, [deepBranch[0], fixture.owner])

        let deepReads = Counter()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, _ in
                if CFEqual(element, deepBranch.last!) { _ = deepReads.next() }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil,
            executeAppleScript: { _ in .error("fixture forbids AppleScript") }
        )

        let result = AccessibilityChannel.defaultGetMixerStates(
            runtime: runtime, stoppingWhen: { false }
        )

        #expect(result.states?.count == 1 && !result.yielded)
        #expect(deepReads.count == 0,
                "a shallow positive Mixer must win before descending an earlier unrelated tree")
    }

    @Test func unnamedInnerWrapperRetainsItsPhysicalOwnerBinding() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            let wrapper = fixture.builder.element(965_993)
            fixture.builder.setRole(wrapper, kAXGroupRole as String)
            fixture.builder.setAttribute(wrapper, kAXDescriptionAttribute as String, "")
            fixture.builder.setChildren(wrapper, [fixture.layout])
            fixture.builder.setChildren(fixture.owner, [fixture.toolbar, wrapper])
            let observed = try await presentation(inspect(fixture))
            #expect(observed["mode"] as? String == "all")
            let filters = try #require(observed["type_filters"] as? [String: Bool])
            #expect(filters.count == 8 && filters.values.allSatisfy { $0 })
        }
    }

    @Test func directModeRadiosDoNotConfuseNarrowWideWithPopulationMode() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture(korean: true)
            let narrow = fixture.builder.element(965_994)
            let wide = fixture.builder.element(965_995)
            // Width labels here are the archived EN native bytes from axdump234.out;
            // this mixed-language fixture tests scope, not native KO width wording.
            for (node, description, value) in [(narrow, "Narrow Channel Strips", 1), (wide, "Wide Channel Strips", 0)] {
                fixture.builder.setRole(node, kAXRadioButtonRole as String)
                fixture.builder.setAttribute(node, kAXDescriptionAttribute as String, description)
                fixture.builder.setAttribute(node, kAXValueAttribute as String, value)
                fixture.builder.setChildren(node, [])
            }
            // Current 12.3 owner toolbar exposes the three mode radios directly. The
            // two width radios also live here, but are not population-mode controls.
            fixture.builder.setChildren(fixture.toolbar, fixture.modeControls + [fixture.filters, narrow, wide])
            let observed = try await presentation(inspect(fixture))
            #expect(observed["mode"] as? String == "all")
            let filters = try #require(observed["type_filters"] as? [String: Bool])
            #expect(filters.count == 8 && filters.values.allSatisfy { $0 })
        }
    }

    @Test(arguments: ["missing", "duplicate", "wrong_role", "unread_description", "cycle"])
    func directModeAuthorityUsesTheSameRefusalRules(defect: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let fixture = Fixture()
            var controls = fixture.modeControls
            if defect == "missing" { controls.removeLast() }
            if defect == "duplicate" { controls.append(fixture.modeControls[0]) }
            if defect == "wrong_role" { fixture.builder.setRole(fixture.modeControls[0], kAXCheckBoxRole as String) }
            fixture.builder.setChildren(fixture.toolbar, controls + [fixture.filters])
            if defect == "cycle" {
                fixture.builder.setChildren(fixture.toolbar, controls + [fixture.filters, fixture.toolbar])
            }
            let observed = try await presentation(inspect(fixture, attributes: { element, attribute in
                defect == "unread_description" && CFEqual(element, fixture.modeControls[0])
                    && attribute == kAXDescriptionAttribute as String
                    ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
            }))
            #expect(observed["mode"] is NSNull)
        }
    }

    @Test(arguments: [false, true])
    func firstLegacyGroupDoesNotSpendReadBudgetOnTrailingSubtrees(earlierScrollArea: Bool) throws {
        enum Budget: Error { case exhausted }
        let fixture = Fixture()
        let wrapper = fixture.builder.element(965_996)
        let winner = fixture.builder.element(965_997)
        let laterGroup = fixture.builder.element(965_998)
        let tail = fixture.builder.element(965_999)
        let scrollArea = fixture.builder.element(965_990)
        for node in [wrapper, winner, laterGroup, tail] {
            fixture.builder.setRole(node, kAXGroupRole as String)
        }
        for node in [winner, laterGroup, scrollArea] {
            fixture.builder.setAttribute(node, kAXIdentifierAttribute as String, "Mixer")
        }
        fixture.builder.setRole(scrollArea, kAXScrollAreaRole as String)
        fixture.builder.setChildren(scrollArea, [])
        fixture.builder.setChildren(winner, [fixture.layout])
        fixture.builder.setChildren(wrapper, [winner])
        fixture.builder.setChildren(fixture.owner, [wrapper])
        fixture.builder.setChildren(laterGroup, [])
        fixture.builder.setChildren(tail, [])
        fixture.builder.setChildren(fixture.window,
                                    (earlierScrollArea ? [scrollArea] : []) + [fixture.owner, laterGroup, tail])
        let budget = StopRead()
        let trailingReads = Counter()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, _ in
                if CFEqual(element, laterGroup) || CFEqual(element, tail) {
                    _ = trailingReads.next()
                    budget.observe(stop: true)
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil,
            executeAppleScript: { _ in .error("fixture forbids AppleScript") }
        )
        do {
            let result = try AXLogicProElements.mixerPopulationAreaLookup(
                in: fixture.window, runtime: runtime, checking: {
                    // A trailing read consumes the virtual budget. No clock or sleep
                    // participates in this test's acquisition deadline.
                    if budget.isStopped { throw Budget.exhausted }
                }
            )
            let binding = try #require(result.binding)
            #expect(CFEqual(binding.mixer, winner))
            #expect(binding.owners.count == 1 && CFEqual(binding.owners[0], fixture.owner))
            let expectedPath = [fixture.window, fixture.owner, wrapper, winner]
            #expect(binding.path.count == expectedPath.count)
            #expect(zip(binding.path, expectedPath).allSatisfy { CFEqual($0, $1) })
        } catch Budget.exhausted {
            Issue.record("a decisive legacy group must return before spending the trailing read budget")
        }
        #expect(trailingReads.next() == 1, "no later group or unrelated subtree may be read after the first legacy group")
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    @Test func legacyGroupDiscoveryChecksCancellationBeforeItsFirstRead() throws {
        enum Stop: Error { case requested }
        let fixture = Fixture()
        fixture.builder.setAttribute(fixture.owner, kAXIdentifierAttribute as String, "Mixer")
        let reads = Counter()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app, attributeValueHandler: { _, _ in
                _ = reads.next()
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil,
            executeAppleScript: { _ in .error("fixture forbids AppleScript") }
        )
        do {
            _ = try AXLogicProElements.mixerPopulationAreaLookup(
                in: fixture.window, runtime: runtime, checking: { throw Stop.requested }
            )
            Issue.record("discovery must observe cancellation before selecting a legacy group")
        } catch Stop.requested {}
        #expect(reads.next() == 1)
    }

    @Test func registeredProducerDoesNotAmplifyFocusReadsForNonHelpMetadata() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            var readings: [(focus: Int, help: Int)] = []
            for neutralCount in [0, 8] {
                let fixture = Fixture()
                let neutral = (0..<neutralCount).map { fixture.builder.element(966_100 + $0) }
                for node in neutral {
                    fixture.builder.setRole(node, kAXGroupRole as String)
                    fixture.builder.setChildren(node, [])
                }
                fixture.builder.setChildren(fixture.window, [fixture.owner] + neutral)
                let focusReads = Counter()
                let helpReads = Counter()
                let focus = actualFocusReader(fixture, reads: focusReads)
                let observed = try await presentation(inspect(fixture, rawAttributes: { _, attribute in
                    if attribute == kAXHelpAttribute as String { _ = helpReads.next() }
                    return nil
                }, keyboardFocus: focus))
                #expect(observed["mode"] as? String == "all")
                readings.append((focusReads.count, helpReads.count))
            }
            let addedFocusReads = readings[1].focus - readings[0].focus
            let addedHelpReads = readings[1].help - readings[0].help
            #expect(addedHelpReads == 0, "Completely read noncandidate leaves add no side-effecting Help")
            #expect(addedFocusReads == addedHelpReads,
                    "additional metadata must retain one focus check per AXHelp, without another focus acquisition before each non-Help read")
        }
    }

    @Test(arguments: ["help", "stage"])
    func registeredProducerKeepsHelpAndStageTextEditingChecks(boundary: String) async throws {
        let fixture = Fixture()
        let edited = StopRead()
        let refused = StopRead()
        let focusReads = Counter()
        let focus = actualFocusReader(fixture, reads: focusReads, editing: {
            let editing = edited.isStopped
            if editing { refused.observe(stop: true) }
            return editing
        })
        let body = try await inspect(fixture, rawAttributes: { element, attribute in
            // Discovery asks for Help after these metadata. Presentation's last
            // checkbox value instead has no Help before the next full stage check.
            let trigger = boundary == "help"
                ? CFEqual(element, fixture.owner) && attribute == kAXIdentifierAttribute as String
                : CFEqual(element, fixture.filterControls[7]) && attribute == kAXValueAttribute as String
            edited.observe(stop: trigger)
            if refused.isStopped { refused.observe(stop: false) }
            return nil
        }, keyboardFocus: focus, expectSuccess: false)
        #expect(edited.isStopped && refused.isStopped)
        #expect(refused.laterReads == 0, "no checked AX read may follow a focus refusal")
        #expect(body["error"] as? String == "readback_unavailable")
        #expect(body["snapshot_id"] == nil)
    }

    @Test(arguments: ["cancel", "ownership"])
    func registeredProducerStopsOnNonHelpLifecycleLoss(loss: String) async throws {
        let fixture = Fixture()
        let neutral = fixture.builder.element(966_120)
        fixture.builder.setRole(neutral, kAXGroupRole as String)
        fixture.builder.setChildren(neutral, [])
        fixture.builder.setChildren(fixture.window, [fixture.owner, neutral])
        let stopped = StopRead()
        let gate = LogicMutationGate()
        let body = try await inspect(fixture, rawAttributes: { element, attribute in
            let trigger = CFEqual(element, neutral) && attribute == kAXIdentifierAttribute as String
            stopped.observe(stop: trigger)
            if trigger {
                if loss == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
                else {
                    _ = gate.tryAcquire(operation: "test.successor", now: .distantFuture)
                }
            }
            return nil
        }, gate: gate, expectSuccess: false)
        #expect(stopped.isStopped)
        #expect(stopped.laterReads == 0, "lifecycle loss must be checked before the next non-Help metadata")
        #expect(body["error"] as? String == (loss == "cancel" ? "cancelled" : "readback_unavailable"))
        #expect(body["snapshot_id"] == nil)
    }

    @Test func omittedPerReadCallbackRetainsGenericStoppingWhenSemantics() async throws {
        let fixture = Fixture()
        let stopped = StopRead()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app, attributeValueHandler: { element, attribute in
                stopped.observe(stop: CFEqual(element, fixture.owner) && attribute == kAXIdentifierAttribute as String)
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil,
            executeAppleScript: { _ in .error("fixture forbids AppleScript") }
        )
        let channel = AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true }, logicRuntime: runtime
        ))
        let context = OperationTraceContext(mutationGateAcquired: true)
        await OperationTraceContext.$current.withValue(context) {
            do {
                _ = try await channel.readFreshSessionPopulation(
                    request: .init(domains: [.strips]), fileReader: .unavailable,
                    stoppingWhen: { stopped.isStopped }
                )
                Issue.record("the generic stop must still be asked before each checked metadata read")
            } catch let error as SessionPopulationObservation.NavigationAcquisitionError {
                switch error.cause {
                case SessionPopulationObservation.AcquisitionError.textEditing: break
                default: Issue.record("unexpected wrapped acquisition error: \(error.cause)")
                }
            } catch {
                Issue.record("unexpected acquisition error: \(error)")
            }
        }
        #expect(stopped.isStopped && stopped.laterReads == 0)
        #expect(fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty)
    }

    private func actualFocusReader(
        _ fixture: Fixture, reads: Counter,
        editing: @escaping @Sendable () -> Bool = { false }
    ) -> @Sendable () -> AccessibilityChannel.LogicKeyboardFocus {
        let focused = fixture.builder.element(966_090)
        fixture.builder.setAttribute(fixture.app, kAXFocusedUIElementAttribute as String, focused)
        fixture.builder.setRole(focused, kAXGroupRole as String)
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app, attributeValueHandler: { element, attribute in
                if CFEqual(element, fixture.app), attribute == kAXFocusedUIElementAttribute as String {
                    _ = reads.next()
                }
                if CFEqual(element, focused), attribute == kAXRoleAttribute as String, editing() {
                    return .some(kAXTextFieldRole as NSString)
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil,
            executeAppleScript: { _ in .error("fixture forbids AppleScript") }
        )
        return { AccessibilityChannel.readLogicKeyboardFocus(runtime: runtime) }
    }

    private func presentation(_ body: [String: Any]) throws -> [String: Any] {
        let strips = try #require(body["strips"] as? [String: Any])
        #expect(strips["coverage"] as? String == "partial")
        let witnesses = try #require(strips["witnesses"] as? [String: Any])
        return try #require(witnesses["presentation"] as? [String: Any])
    }
}
