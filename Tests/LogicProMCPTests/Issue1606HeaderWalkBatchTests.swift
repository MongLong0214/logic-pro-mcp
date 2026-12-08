@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1606: `set_volume` resolves its header through `allTrackHeadersRead`, whose window walk took
/// ~48 ms of an ~80 ms write on Logic 13.0 (7801) because it read role, identifier and children of
/// every node in separate messages. The walk now asks for the three in one message per node, like
/// the verified walk. The answer must not change, and nodes outside the rail must not be read
/// one attribute at a time.
@Suite("Issue1606HeaderWalkBatch")
struct Issue1606HeaderWalkBatchTests {
    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func record(_ event: String) { lock.withLock { events.append(event) } }
        var calls: [String] { lock.withLock { events } }
    }

    private func read(bulk: Bool) -> (headers: Int?, single: [String], batches: Int) {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let window = builder.element(1_606_000)
        let split = builder.element(1_606_001), pane = builder.element(1_606_002), leaf = builder.element(1_606_003)
        let list = builder.element(1_606_010)
        let trailing = builder.element(1_606_030), trailingChild = builder.element(1_606_031)
        let rows = (0..<3).map { builder.element(1_606_020 + $0) }
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(split, kAXSplitGroupRole as String)
        builder.setRole(pane, kAXScrollAreaRole as String)
        builder.setRole(leaf, kAXStaticTextRole as String)
        builder.setChildren(window, [split, list, trailing])
        builder.setRole(trailing, kAXGroupRole as String)
        builder.setChildren(trailing, [trailingChild])
        builder.setRole(trailingChild, kAXStaticTextRole as String)
        builder.setChildren(trailingChild, [])
        builder.setChildren(split, [pane])
        builder.setChildren(pane, [leaf])
        builder.setChildren(leaf, [])
        builder.setRole(list, kAXListRole as String)
        builder.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
        builder.setChildren(list, rows)
        for row in rows {
            builder.setRole(row, kAXLayoutItemRole as String)
            builder.setChildren(row, [])
        }
        let base = builder.makeAXRuntime()
        let walked = [split, pane, leaf]
        @Sendable func tag(_ element: AXUIElement, _ what: String) {
            if walked.contains(where: { CFEqual($0, element) }) { reads.record(what) }
            if CFEqual(element, trailing) || CFEqual(element, trailingChild) { reads.record("after_rail") }
        }
        let bulkRead: @Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError> = { element, attributes in
            reads.record("batch")
            tag(element, "batched")
            return .success(attributes.map { attribute -> AnyObject in
                if attribute == kAXChildrenAttribute as String { return base.children(element) as CFArray }
                if let value = base.attributeValue(element, attribute) { return value }
                var error = AXError.noValue
                return AXValueCreate(.axError, &error)!
            })
        }
        let batch = bulk ? bulkRead : nil
        let runtime = AXHelpers.Runtime(axApp: base.axApp, attributeValue: { element, attribute in
            tag(element, attribute); return base.attributeValue(element, attribute)
        }, setAttributeValue: base.setAttributeValue, children: { element in
            tag(element, "children"); return base.children(element)
        }, performAction: base.performAction, childCount: base.childCount,
            childrenResult: { element in tag(element, "children"); return .success(base.children(element)) },
            attributeValueResult: { element, attribute in
                tag(element, attribute)
                if attribute == kAXChildrenAttribute as String { return .success(base.children(element) as CFArray) }
                guard let value = base.attributeValue(element, attribute) else {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return .success(value)
            }, attributeValuesResult: batch)
        let result = AXLogicProElements.allTrackHeadersRead(in: window, runtime: .init(logicProPID: { 1 }, ax: runtime))
        let count: Int?
        if case .read(let headers) = result { count = headers.count } else { count = nil }
        return (count, reads.calls, reads.calls.filter { $0 == "batch" }.count)
    }

    @Test("the header walk reads each node outside the rail in one message and finds the same rail")
    func walkBatchesPerNode() {
        let legacy = read(bulk: false), batched = read(bulk: true)
        #expect(legacy.headers == 3)
        #expect(batched.headers == legacy.headers)
        #expect(batched.batches > 0)
        let single = batched.single.filter { !["batch", "batched"].contains($0) }
        #expect(single.isEmpty, "single-attribute reads on walked nodes: \(single)")
    }

    @Test("nodes after the first Track Headers list are not read, batched or not")
    func walkStopsAtTheRail() {
        #expect(!read(bulk: false).single.contains("after_rail"))
        #expect(!read(bulk: true).single.contains("after_rail"))
    }
}

/// Logic 13.0 exposes its rail as an AXGroup with selectable AXLayoutItem rows (measured: lists=0,
/// scroll areas=0, groups=1). The rows' own controls are not rail candidates and are not walked.
@Suite("Issue1606RailGroupPrune")
struct Issue1606RailGroupPruneTests {
    @Test("the walk finds the Logic 13 rail group and does not descend into its rows")
    func railGroupRowsAreNotWalked() {
        final class Seen: @unchecked Sendable {
            private let lock = NSLock(); private var hit = false
            func mark() { lock.withLock { hit = true } }
            var any: Bool { lock.withLock { hit } }
        }
        let builder = FakeAXRuntimeBuilder(), seen = Seen()
        let window = builder.element(1_606_100), rail = builder.element(1_606_101)
        let rows = (0..<2).map { builder.element(1_606_110 + $0) }
        let sliders = (0..<2).map { builder.element(1_606_120 + $0) }
        builder.setRole(window, kAXWindowRole as String)
        builder.setChildren(window, [rail])
        builder.setRole(rail, kAXGroupRole as String)
        builder.setChildren(rail, rows)
        builder.setAttribute(rail, kAXSelectedChildrenAttribute as String, [rows[0]] as CFArray)
        for (row, slider) in zip(rows, sliders) {
            builder.setRole(row, kAXLayoutItemRole as String)
            builder.setChildren(row, [slider])
            builder.setRole(slider, kAXSliderRole as String)
            builder.setChildren(slider, [])
        }
        let base = builder.makeAXRuntime()
        @Sendable func tag(_ element: AXUIElement) { if sliders.contains(where: { CFEqual($0, element) }) { seen.mark() } }
        let runtime = AXHelpers.Runtime(axApp: base.axApp, attributeValue: { element, attribute in
            tag(element); return base.attributeValue(element, attribute)
        }, setAttributeValue: base.setAttributeValue, children: { element in
            tag(element); return base.children(element)
        }, performAction: base.performAction, childCount: base.childCount,
            childrenResult: { element in tag(element); return .success(base.children(element)) },
            attributeValueResult: { element, attribute in
                tag(element)
                if attribute == kAXChildrenAttribute as String { return .success(base.children(element) as CFArray) }
                guard let value = base.attributeValue(element, attribute) else {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return .success(value)
            }, attributeValuesResult: nil)
        let result = AXLogicProElements.allTrackHeadersRead(in: window, runtime: .init(logicProPID: { 1 }, ax: runtime))
        guard case .read(let headers) = result else { Issue.record("rail not read: \(result)"); return }
        #expect(headers.count == 2)
        #expect(!seen.any, "the walk read a control inside a rail row")
    }
}
