@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1677 review round 1 (PR1677-01 to -05), each on the fake AX runtime.
@Suite("#1565 review round 1", .serialized)
struct Issue1565ReviewRound1Tests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    private static func body(_ result: ChannelResult) throws -> [String: Any] {
        let data = try #require(result.message.data(using: .utf8))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: PR1677-01

    @Test("a census cut off by its budget refuses the read; an unrelated toolbar never answers")
    func budgetCutoffRefusesInsteadOfLegacyToolbar() throws {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(159_000), window = builder.element(159_001)
        let toolbar = builder.element(159_002), bar = builder.element(159_003), big = builder.element(159_004)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(toolbar, kAXToolbarRole as String); builder.setChildren(toolbar, [])
        builder.setRole(bar, kAXGroupRole as String)
        builder.setAttribute(bar, kAXDescriptionAttribute as String, "Control Bar")
        var controls: [AXUIElement] = []
        for (offset, label) in ["Play", "Record"].enumerated() {
            let control = builder.element(159_010 + offset)
            builder.setRole(control, kAXCheckBoxRole as String)
            builder.setAttribute(control, kAXDescriptionAttribute as String, label)
            builder.setAttribute(control, kAXValueAttribute as String, label == "Play" ? 1 : 0)
            builder.setChildren(control, [])
            controls.append(control)
        }
        builder.setChildren(bar, controls)
        builder.setRole(big, kAXGroupRole as String)
        let leaves = (0...AXLogicProElements.controlBarCensusUniqueNodeBudget).map { builder.element(200_000 + $0) }
        for leaf in leaves { builder.setRole(leaf, kAXStaticTextRole as String); builder.setChildren(leaf, []) }
        builder.setChildren(big, leaves)
        builder.setChildren(window, [toolbar, big, bar])
        let base = builder.makeAXRuntime(appElement: app, setAttributeHandler: { _, _, _ in false },
            performActionHandler: { _, _ in false })
        // The whole-window batch fails, so the scalar census runs and meets its budget.
        let ax = AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { _, _ in .failure(.init(raw: AXError.cannotComplete.rawValue)) })
        let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax)

        let state = AccessibilityChannel.defaultGetTransportState(runtime: runtime)
        #expect(!state.isSuccess)
        let stateBody = try Self.body(state)
        #expect(stateBody["state"] as? String == "C")
        #expect(stateBody["control_bar_refusal"] as? String
            == "control_bar_census_refused:unique_node_budget_exceeded")
        #expect(stateBody["isPlaying"] == nil)

        let tempo = AccessibilityChannel.defaultGetObservedTempo(runtime: runtime)
        #expect(!tempo.isSuccess)
        let tempoBody = try Self.body(tempo)
        #expect(tempoBody["control_bar_refusal"] as? String
            == "control_bar_census_refused:unique_node_budget_exceeded")
    }

    // MARK: PR1677-02

    private struct TableFixture {
        let builder = FakeAXRuntimeBuilder()
        let window: AXUIElement, table: AXUIElement, outline: AXUIElement, rows: [AXUIElement]
        init() {
            window = builder.element(159_100); table = builder.element(159_101); outline = builder.element(159_102)
            builder.setRole(table, kAXTableRole as String)
            builder.setRole(outline, kAXOutlineRole as String)
            let made = builder
            let built = (0..<3).map { made.element(159_110 + $0) }
            rows = built
            for row in built { builder.setRole(row, kAXRowRole as String); builder.setChildren(row, []) }
            builder.setChildren(table, built); builder.setChildren(outline, built)
            builder.setChildren(window, [table, outline])
        }
        func isPruned(_ element: AXUIElement) -> Bool { CFEqual(element, table) || CFEqual(element, outline) }
    }

    /// Any AXChildren request on the table or outline is recorded and answers cannotComplete.
    private func pruningRuntime(_ f: TableFixture, _ requests: Calls) -> AXHelpers.Runtime {
        let base = f.builder.makeAXRuntime(
            childrenHandler: { element in
                if f.isPruned(element) { requests.add("children") }
                return nil
            },
            childrenResultHandler: { element in
                guard f.isPruned(element) else { return nil }
                requests.add("childrenResult")
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            },
            setAttributeHandler: { _, _, _ in false }, performActionHandler: { _, _ in false })
        var status = AXError.cannotComplete
        let embedded = AXValueCreate(.axError, &status)!
        return AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { element, attributes in
                .success(attributes.map { attribute -> AnyObject in
                    if attribute == kAXChildrenAttribute as String {
                        if f.isPruned(element) { requests.add("batched AXChildren"); return embedded }
                        return base.children(element) as NSArray
                    }
                    return base.attributeValue(element, attribute) ?? NSNull()
                })
            })
    }

    @Test("the batched census never asks a table or outline for its children")
    func batchedCensusDoesNotRequestTableChildren() throws {
        let f = TableFixture(), requests = Calls()
        let result = AXHelpers.censusDescendantResult(
            of: f.window, role: kAXGroupRole as String, maxDepth: 32, runtime: pruningRuntime(f, requests),
            requiresCompleteTraversal: true, batchingRoleAndChildren: true, deduplicatingElements: true,
            terminalRoles: [kAXButtonRole as String], leafRoles: AXHelpers.contentTableRoles)
        guard case .success(let census) = result else { Issue.record("the census refused"); return }
        #expect(census.candidates == 0)
        #expect(requests.all.isEmpty)
    }

    @Test("the strict Mixer lookup never asks a table or outline for its children")
    func strictMixerLookupDoesNotRequestTableChildren() throws {
        let f = TableFixture(), requests = Calls()
        let ax = pruningRuntime(f, requests)
        let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax)
        _ = try AXLogicProElements.mixerPopulationAreaLookup(in: f.window, runtime: runtime,
            requiresCompleteAbsence: true)
        #expect(requests.all.isEmpty)
    }

    // MARK: PR1677-03

    @Test("a cancel during the first AXChildren read of a wide subtree stops every later read")
    func cancellationStopsEveryWalker() async throws {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(159_200), window = builder.element(159_201), wide = builder.element(159_202)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(wide, kAXGroupRole as String)
        let leaves = (0..<200).map { builder.element(159_300 + $0) }
        for leaf in leaves { builder.setRole(leaf, kAXSliderRole as String); builder.setChildren(leaf, []) }
        builder.setChildren(wide, leaves)
        builder.setChildren(window, [wide])
        let afterCancel = Calls()
        let armed = Calls()
        @Sendable func note(_ what: String) { if Task.isCancelled { afterCancel.add(what) } }
        let runtime = builder.makeLogicRuntime(appElement: app,
            attributeValueHandler: { _, attribute in note("attribute \(attribute)"); return nil },
            attributeValueResultHandler: { _, attribute in note("attributeResult \(attribute)"); return nil },
            childrenHandler: { element in
                note("children")
                if CFEqual(element, wide), armed.all.isEmpty {
                    armed.add("cancelled")
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return nil
            },
            childrenResultHandler: { element in
                note("childrenResult")
                if CFEqual(element, wide), armed.all.isEmpty {
                    armed.add("cancelled")
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return nil
            },
            setAttributeHandler: { _, _, _ in false }, performActionHandler: { _, _ in false })
        let cancelled = await Task { AccessibilityChannel.defaultGetObservedTempo(runtime: runtime) }.value
        #expect(armed.all == ["cancelled"])
        #expect(!cancelled.isSuccess)
        #expect(afterCancel.all.isEmpty)
        // The next read is not held up: it runs to its own answer.
        armed.add("spent")
        let next = await Task { AccessibilityChannel.defaultGetObservedTempo(runtime: runtime) }.value
        #expect(next.message.contains("tempo slider not found"))
    }

    // MARK: PR1677-04

    @Test("an abort names the element it stopped on and the edge that led to it")
    func abortNamesTheStoppingElement() throws {
        let builder = FakeAXRuntimeBuilder()
        let root = builder.element(159_400)
        let kids = (0..<3).map { builder.element(159_410 + $0) }
        for kid in kids { builder.setRole(kid, kAXStaticTextRole as String); builder.setChildren(kid, []) }
        builder.setChildren(root, kids)
        let runtime = builder.makeAXRuntime(setAttributeHandler: nil, performActionHandler: nil)
        // Budget: the third distinct element is the one past it.
        var aborts: [AXHelpers.CensusAbort] = []
        _ = AXLogicProElements.completeControlBarCensus(of: root, matching: [], terminalRoles: [],
            maxDepth: 32, runtime: runtime, maxUniqueNodes: 2, observingAbort: { aborts.append($0) })
        let budget = try #require(aborts.first)
        #expect(budget.attribute == "unique_nodes")
        #expect(CFEqual(try #require(budget.element), kids[2]))
        #expect(CFEqual(try #require(budget.parent), root))
        #expect(budget.childIndex == 2)
        // Depth bound: the unvisited child, not the last element observed.
        aborts = []
        _ = AXLogicProElements.completeControlBarCensus(of: root, matching: [], terminalRoles: [],
            maxDepth: 0, runtime: runtime, observingAbort: { aborts.append($0) })
        let depth = try #require(aborts.first)
        #expect(depth.attribute == "depth_bound")
        #expect(CFEqual(try #require(depth.element), kids[0]))
        #expect(depth.childIndex == 0)
        // A batched pass whose root children read fails reports it, at the root.
        let failing = builder.makeAXRuntime(
            childrenResultHandler: { _ in .failure(.init(raw: AXError.failure.rawValue)) },
            setAttributeHandler: nil, performActionHandler: nil)
        let batched = AXHelpers.Runtime(axApp: failing.axApp, attributeValue: failing.attributeValue,
            setAttributeValue: failing.setAttributeValue, children: failing.children,
            performAction: failing.performAction, childCount: failing.childCount,
            childrenResult: failing.childrenResult, attributeValueResult: failing.attributeValueResult,
            attributeValuesResult: { _, attributes in .success(attributes.map { _ in NSNull() }) })
        aborts = []
        _ = AXHelpers.censusDescendantResult(of: root, role: kAXGroupRole as String, maxDepth: 32,
            runtime: batched, requiresCompleteTraversal: true, batchingRoleAndChildren: true,
            observingAbort: { aborts.append($0) })
        let rootAbort = try #require(aborts.first)
        #expect(rootAbort.attribute == kAXChildrenAttribute as String)
        #expect(rootAbort.error == "\(AXError.failure.rawValue)")
        #expect(CFEqual(try #require(rootAbort.element), root))
        #expect(rootAbort.depth == 0)
    }

    // MARK: PR1677-05

    @Test("a snapshot whose cutoff precedes the abort does not include it")
    func abortAfterTheCutoffIsNotInTheSnapshot() throws {
        let timeline = ReadTimeline(startNs: 1_000)
        _ = timeline.beginWalk("control_bar_census.batched", atNs: 2_000)
        timeline.noteAbort(.init(attribute: "AXChildren", error: "-25200", role: nil, subrole: nil, depth: 1),
            atNs: 5_000)
        let before = try #require(timeline.snapshot(cutoffNs: 4_000)["ax_walks"] as? [[String: Any]])
        #expect(before.first?["abort"] == nil)
        let after = try #require(timeline.snapshot(cutoffNs: 6_000)["ax_walks"] as? [[String: Any]])
        let abort = try #require(after.first?["abort"] as? [String: Any])
        #expect(abort["attribute"] as? String == "AXChildren")
    }
}
