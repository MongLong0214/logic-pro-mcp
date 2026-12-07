@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1565, shape measured on Logic 13.0 (en-US, 2026-12-07, `--probe-control-bar-census`): with the
/// Browser open the window holds `AXGroup/…/AXScrollArea/AXTable` with thousands of `AXRow`s, each
/// `AXRow/AXCell/AXButton`. The first row's AXButton answers AXChildren with -25200 in both the
/// batched and the scalar read. The batched census stopped there (816 steps); the scalar retry
/// treated the button as a leaf and walked every row (20,000 elements, 91 s).
@Suite("#1565 Browser rows do not stall the Control Bar census", .serialized)
struct Issue1565BatchedSlotFailureTests {
    private final class Reads: @unchecked Sendable {
        var roles: [AXUIElement] = []
        var children: [AXUIElement] = []
        var batches: [AXUIElement] = []
        func count(where predicate: (AXUIElement) -> Bool, in values: [AXUIElement]) -> Int {
            values.filter(predicate).count
        }
    }

    private struct Fixture {
        let window: AXUIElement
        let table: AXUIElement
        let rows: [AXUIElement]
        let buttons: [AXUIElement]
        let runtime: AXHelpers.Runtime
        func isBelowRows(_ element: AXUIElement) -> Bool {
            buttons.contains { CFEqual($0, element) }
        }
    }

    /// `window → AXGroup(failingContainer?) , AXScrollArea → AXTable → rowCount × AXRow → AXCell → AXButton`.
    /// Every button answers AXChildren -25200, batched (embedded AXError) and scalar alike.
    /// `failingContainer` adds a window-level AXGroup whose AXChildren also fails: not a leaf.
    private func fixture(reads: Reads, rowCount: Int = 40, failingContainer: Bool = false) throws -> Fixture {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(156_900)
        let scroll = builder.element(156_901), table = builder.element(156_902)
        builder.setRole(scroll, kAXScrollAreaRole as String); builder.setChildren(scroll, [table])
        builder.setRole(table, kAXTableRole as String)
        var rows: [AXUIElement] = [], buttons: [AXUIElement] = []
        for index in 0..<rowCount {
            let row = builder.element(157_000 + index * 3)
            let cell = builder.element(157_001 + index * 3)
            let button = builder.element(157_002 + index * 3)
            builder.setRole(row, kAXRowRole as String); builder.setChildren(row, [cell])
            builder.setRole(cell, kAXCellRole as String); builder.setChildren(cell, [button])
            builder.setRole(button, kAXButtonRole as String)
            rows.append(row); buttons.append(button)
        }
        builder.setChildren(table, rows)
        var top = [scroll]
        let container = builder.element(156_903)
        if failingContainer {
            builder.setRole(container, kAXGroupRole as String)
            top.insert(container, at: 0)
        }
        builder.setChildren(window, top)
        let failure = AXHelpers.AXStatusError(raw: AXError.failure.rawValue)
        let failingButtons = buttons
        let failsChildren: @Sendable (AXUIElement) -> Bool = { element in
            failingButtons.contains { CFEqual($0, element) } || (failingContainer && CFEqual(element, container))
        }
        var nativeStatus = AXError.failure
        let nativeError = try #require(AXValueCreate(.axError, &nativeStatus))
        let base = builder.makeAXRuntime(
            attributeValueResultHandler: { element, attribute in
                if attribute == kAXRoleAttribute as String { reads.roles.append(element) }
                return nil
            },
            childrenResultHandler: { element in
                reads.children.append(element)
                return failsChildren(element) ? .failure(failure) : nil
            },
            setAttributeHandler: { _, _, _ in Issue.record("a census cannot write"); return false },
            performActionHandler: { _, _ in Issue.record("a census cannot act"); return false })
        let runtime = AXHelpers.Runtime(
            axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { element, attributes in
                reads.batches.append(element)
                return .success(attributes.map { attribute -> AnyObject in
                    if attribute == kAXChildrenAttribute as String {
                        return failsChildren(element) ? nativeError : base.children(element) as NSArray
                    }
                    return base.attributeValue(element, attribute) ?? NSNull()
                })
            })
        return Fixture(window: window, table: table, rows: rows, buttons: buttons, runtime: runtime)
    }

    @Test("a Browser-shaped table neither stops the batched census nor is walked row by row")
    func browserRowsDoNotStallTheCensus() throws {
        let reads = Reads()
        let f = try fixture(reads: reads)
        let timeline = ReadTimeline()
        try ReadTimeline.$current.withValue(timeline) {
            #expect(AXLogicProElements.getControlBar(in: f.window, runtime: f.runtime) == nil)
            let walks = try #require(timeline.snapshot()["ax_walks"] as? [[String: Any]])
            #expect(walks.compactMap { $0["name"] as? String } == ["control_bar_census.batched"])
            let completed = try #require(walks.first?["completed"] as? Bool)
            #expect(completed)
        }
        // The table's role and child list were read once; nothing inside it was read.
        #expect(reads.count(where: { CFEqual($0, f.table) }, in: reads.batches) == 1)
        #expect(reads.count(where: { e in f.rows.contains { CFEqual($0, e) } }, in: reads.batches) == 0)
        #expect(reads.count(where: f.isBelowRows, in: reads.batches) == 0)
        #expect(reads.count(where: f.isBelowRows, in: reads.children) == 0)
        #expect(reads.roles.isEmpty)
    }

    @Test("an unreadable container outside the rows still refuses, and read_timing names why")
    func unreadableContainerRefusesWithCause() throws {
        let reads = Reads()
        let f = try fixture(reads: reads, failingContainer: true)
        let timeline = ReadTimeline()
        try ReadTimeline.$current.withValue(timeline) {
            #expect(AXLogicProElements.getControlBar(in: f.window, runtime: f.runtime) == nil)
            let walks = try #require(timeline.snapshot()["ax_walks"] as? [[String: Any]])
            #expect(walks.compactMap { $0["name"] as? String } == [
                "control_bar_census.batched", "control_bar_census.scalar",
            ])
            for walk in walks {
                let completed = try #require(walk["completed"] as? Bool)
                #expect(!completed)
                let abort = try #require(walk["abort"] as? [String: Any])
                #expect(abort["attribute"] as? String == kAXChildrenAttribute as String)
                #expect(abort["error"] as? String == "\(AXError.failure.rawValue)")
                #expect(abort["role"] as? String == kAXGroupRole as String)
                #expect(abort["depth"] as? Int == 1)
                let step = try #require(abort["step"] as? Int)
                let steps = try #require(walk["steps"] as? Int)
                #expect(step > 0 && step <= steps)
            }
            let line = ReadTimeline.logLine(route: "r", outcome: "o", snapshot: timeline.snapshot())
            #expect(line.contains("abort=AXChildren:\(AXError.failure.rawValue)@step"))
        }
    }

    @Test("the scalar census refuses past its unique-node budget, with a named reason")
    func scalarCensusHasAUniqueNodeBudget() throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_700)
        let nodes = (0..<50).map { builder.element(156_710 + $0) }
        for node in nodes {
            builder.setRole(node, kAXStaticTextRole as String); builder.setChildren(node, [])
        }
        builder.setChildren(root, nodes)
        let runtime = builder.makeAXRuntime(
            attributeValueResultHandler: { element, attribute in
                if attribute == kAXRoleAttribute as String { reads.roles.append(element) }
                return nil
            },
            setAttributeHandler: nil, performActionHandler: nil)
        var aborts: [AXHelpers.CensusAbort] = []
        let bounded = AXLogicProElements.completeControlBarCensus(
            of: root, matching: [kAXGroupRole as String], terminalRoles: [kAXButtonRole as String],
            maxDepth: 32, runtime: runtime, maxUniqueNodes: 10, observingAbort: { aborts.append($0) })
        guard case .failure(let error) = bounded else { Issue.record("an over-budget census completed"); return }
        #expect(error == .uniqueNodeBudgetExceeded)
        #expect(reads.roles.count == 10)
        #expect(aborts.map(\.attribute) == ["unique_nodes"])
        #expect(aborts.first?.error == "unique_node_budget_exceeded")

        let unbounded = AXLogicProElements.completeControlBarCensus(
            of: root, matching: [kAXGroupRole as String], terminalRoles: [kAXButtonRole as String],
            maxDepth: 32, runtime: runtime, maxUniqueNodes: 50)
        guard case .success(let census) = unbounded else { Issue.record("a census within budget refused"); return }
        #expect(census.candidates == 0)
    }

    @Test("the census probe names the failing element's path, slots and scalar reads")
    func probeNamesTheFailingElement() throws {
        let reads = Reads()
        let f = try fixture(reads: reads)
        let report = ControlBarCensusProbe.report(window: f.window, runtime: f.runtime)
        let passes = try #require(report["passes"] as? [[String: Any]])
        // The current passes run first and the 3.20.2 comparison last (#1677 review, CB-06).
        #expect(passes.compactMap { $0["pass"] as? String } == ["batched", "scalar", "batched_whole_window"])
        let whole = try #require(passes.last)
        let wholeCompleted = try #require(whole["completed"] as? Bool)
        #expect(!wholeCompleted)
        #expect(whole["error"] as? String == "\(AXError.failure.rawValue)")
        #expect(whole["last_element_path"] as? String
            == "AXWindow/AXScrollArea[0]/AXTable[0]/AXRow[0]/AXCell[0]/AXButton[0]")
        let slots = try #require(whole["last_element_batched_slots"] as? [String: String])
        #expect(slots["AXChildren"] == "status:\(AXError.failure.rawValue)")
        let roleSlot = try #require(slots["AXRole"])
        #expect(roleSlot.hasSuffix(":AXButton"))
        let scalar = try #require(whole["last_element_scalar_reads"] as? [String: String])
        #expect(scalar["AXChildren"] == "status:\(AXError.failure.rawValue)")
        for later in passes.dropLast() {
            let completed = try #require(later["completed"] as? Bool)
            #expect(completed)
        }
    }

    @Test("the Mixer area search reads a table's role but nothing inside it")
    func mixerSearchDoesNotWalkATable() throws {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(158_000), table = builder.element(158_001)
        builder.setRole(table, kAXTableRole as String)
        var inside: [AXUIElement] = []
        var rows: [AXUIElement] = []
        for index in 0..<40 {
            let row = builder.element(158_100 + index * 2), cell = builder.element(158_101 + index * 2)
            builder.setRole(row, kAXRowRole as String); builder.setChildren(row, [cell])
            builder.setRole(cell, kAXCellRole as String); builder.setChildren(cell, [])
            rows.append(row); inside += [row, cell]
        }
        builder.setChildren(table, rows)
        builder.setChildren(window, [table])
        let below = inside
        let reads = Reads()
        let runtime = builder.makeLogicRuntime(
            attributeValueHandler: { element, _ in
                if below.contains(where: { CFEqual($0, element) }) { reads.roles.append(element) }
                return nil
            },
            attributeValueResultHandler: { element, _ in
                if below.contains(where: { CFEqual($0, element) }) { reads.roles.append(element) }
                return nil
            },
            childrenHandler: { element in
                if below.contains(where: { CFEqual($0, element) }) { reads.children.append(element) }
                return nil
            },
            childrenResultHandler: { element in
                if below.contains(where: { CFEqual($0, element) }) { reads.children.append(element) }
                return nil
            },
            setAttributeHandler: { _, _, _ in Issue.record("a lookup cannot write"); return false },
            performActionHandler: { _, _ in Issue.record("a lookup cannot act"); return false })
        let result = try AXLogicProElements.mixerPopulationAreaLookup(in: window, runtime: runtime)
        #expect(result.lookup.mixer == nil)
        #expect(reads.roles.isEmpty)
        #expect(reads.children.isEmpty)
    }
}
