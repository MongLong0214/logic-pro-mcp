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

/// Review TH-01/TH-02 (#1714): the batched walk must pick the same first row the scalar walk does.
@Suite("Issue1606RailPrecedence")
struct Issue1606RailPrecedenceTests {
    /// window -> [group(selectable rail) -> [row0, intended list -> [r0]], later list -> [d0]]
    private func firstRow(failListBatch: Bool) -> (AXUIElement?, AXUIElement, AXUIElement) {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(1_606_200), group = builder.element(1_606_201)
        let groupRow = builder.element(1_606_202), intended = builder.element(1_606_203)
        let intendedRow = builder.element(1_606_204), later = builder.element(1_606_205)
        let laterRow = builder.element(1_606_206)
        builder.setRole(window, kAXWindowRole as String)
        builder.setChildren(window, [group, later])
        builder.setRole(group, kAXGroupRole as String)
        builder.setChildren(group, [groupRow, intended])
        builder.setAttribute(group, kAXSelectedChildrenAttribute as String, [groupRow] as CFArray)
        for list in [intended, later] {
            builder.setRole(list, kAXListRole as String)
            builder.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
        }
        builder.setChildren(intended, [intendedRow])
        builder.setChildren(later, [laterRow])
        for row in [groupRow, intendedRow, laterRow] {
            builder.setRole(row, kAXLayoutItemRole as String)
            builder.setChildren(row, [])
        }
        let base = builder.makeAXRuntime()
        let batch: @Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError> = { element, attributes in
            if failListBatch, CFEqual(element, intended) { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
            return .success(attributes.map { attribute -> AnyObject in
                if attribute == kAXChildrenAttribute as String { return base.children(element) as CFArray }
                if let value = base.attributeValue(element, attribute) { return value }
                var error = AXError.noValue
                return AXValueCreate(.axError, &error)!
            })
        }
        let runtime = AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: { .success(base.children($0)) },
            attributeValueResult: { element, attribute in
                if attribute == kAXChildrenAttribute as String { return .success(base.children(element) as CFArray) }
                guard let value = base.attributeValue(element, attribute) else {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return .success(value)
            }, attributeValuesResult: batch)
        let result = AXLogicProElements.allTrackHeadersRead(in: window, runtime: .init(logicProPID: { 1 }, ax: runtime))
        guard case .read(let headers) = result else { return (nil, intendedRow, laterRow) }
        return (headers.first, intendedRow, laterRow)
    }

    @Test("a named list inside a selectable group still outranks the group and a later list")
    func listUnderGroupWins() throws {
        let (row, intended, _) = firstRow(failListBatch: false)
        #expect(CFEqual(try #require(row), intended))
    }

    @Test("a failed batch on the named list recovers by scalar reads instead of yielding a later rail")
    func failedBatchRecovers() throws {
        let (row, intended, _) = firstRow(failListBatch: true)
        #expect(CFEqual(try #require(row), intended))
    }

    @Test("a mistyped batch value on the first of two equal named rails falls back to scalar reads")
    func mistypedBatchProjectionRecovers() throws {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(1_606_300)
        let first = builder.element(1_606_301), second = builder.element(1_606_302)
        let firstRow = builder.element(1_606_303), secondRow = builder.element(1_606_304)
        builder.setRole(window, kAXWindowRole as String)
        builder.setChildren(window, [first, second])
        for (list, row) in [(first, firstRow), (second, secondRow)] {
            builder.setRole(list, kAXListRole as String)
            builder.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
            builder.setChildren(list, [row])
            builder.setRole(row, kAXLayoutItemRole as String)
            builder.setChildren(row, [])
        }
        let base = builder.makeAXRuntime()
        let batch: @Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError> = { element, attributes in
            .success(attributes.map { attribute -> AnyObject in
                if CFEqual(element, first), attribute != kAXRoleAttribute as String { return NSNumber(value: 7) }
                if attribute == kAXChildrenAttribute as String { return base.children(element) as CFArray }
                if let value = base.attributeValue(element, attribute) { return value }
                var error = AXError.noValue
                return AXValueCreate(.axError, &error)!
            })
        }
        let runtime = AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: { .success(base.children($0)) },
            attributeValueResult: { element, attribute in
                if attribute == kAXChildrenAttribute as String { return .success(base.children(element) as CFArray) }
                guard let value = base.attributeValue(element, attribute) else {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return .success(value)
            }, attributeValuesResult: batch)
        let result = AXLogicProElements.allTrackHeadersRead(in: window, runtime: .init(logicProPID: { 1 }, ax: runtime))
        guard case .read(let headers) = result else { Issue.record("rail not read: \(result)"); return }
        #expect(headers.count == 1)
        #expect(CFEqual(try #require(headers.first), firstRow))
    }
}
