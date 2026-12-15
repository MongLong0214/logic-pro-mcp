@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1618: with the List Editors pane open on Logic 13.0 (7801), the Event List's cells answer
/// AXChildren with -25200. The viewport census walked into that table, failed, and inspect_session
/// returned no associations, so the send workflow refused before writing.
@Suite("#1618 viewport census and an open Event List")
struct Issue1618ViewportCensusTests {
    private struct Fixture: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let window: AXUIElement, scrollArea: AXUIElement, scrollBar: AXUIElement
        let eventList: AXUIElement, row: AXUIElement, cell: AXUIElement
        let tracksArea: AXUIElement, tracksContent: AXUIElement, tracksBar: AXUIElement
        init() {
            window = builder.element(161_800); scrollArea = builder.element(161_801); scrollBar = builder.element(161_802)
            eventList = builder.element(161_803); row = builder.element(161_804); cell = builder.element(161_805)
            tracksArea = builder.element(161_806); tracksContent = builder.element(161_807); tracksBar = builder.element(161_808)
            for area in [scrollArea, tracksArea] { builder.setRole(area, kAXScrollAreaRole as String) }
            for bar in [scrollBar, tracksBar] { builder.setRole(bar, kAXScrollBarRole as String); builder.setChildren(bar, []) }
            builder.setRole(eventList, kAXTableRole as String)
            builder.setRole(row, kAXRowRole as String)
            builder.setRole(cell, kAXCellRole as String)
            builder.setRole(tracksContent, kAXGroupRole as String)
            builder.setChildren(tracksContent, [])
            builder.setChildren(row, [cell])
            builder.setChildren(eventList, [row])
            builder.setChildren(scrollArea, [eventList, scrollBar])
            builder.setChildren(tracksArea, [tracksContent, tracksBar])
            builder.setChildren(window, [tracksArea, scrollArea])
        }
    }

    /// The Event List's cell refuses AXChildren the way Logic 13.0 does, in the batched read too.
    private func runtime(_ f: Fixture) -> AXHelpers.Runtime {
        let base = f.builder.makeAXRuntime(
            childrenResultHandler: { element in
                CFEqual(element, f.cell) ? .failure(.init(raw: AXError.failure.rawValue)) : nil
            },
            setAttributeHandler: { _, _, _ in false }, performActionHandler: { _, _ in false })
        var status = AXError.failure
        let refused = AXValueCreate(.axError, &status)!
        return AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { element, attributes in
                .success(attributes.map { attribute -> AnyObject in
                    if attribute == kAXChildrenAttribute as String {
                        if CFEqual(element, f.cell) { return refused }
                        return base.children(element) as NSArray
                    }
                    return base.attributeValue(element, attribute) ?? NSNull()
                })
            })
    }

    @Test("the viewport census succeeds past an Event List whose cells refuse AXChildren and keeps only the Tracks scroll bar")
    func viewportCensusSkipsTheEventList() throws {
        let f = Fixture()
        guard case .success(let census) = AXLogicProElements.viewportScrollBarCensus(of: f.window, runtime: runtime(f)) else {
            Issue.record("the viewport census refused because of the Event List")
            return
        }
        // The Event List's own scroll bar scrolls the table, not the Tracks or Mixer viewport.
        #expect(census.matches.count == 1)
        let kept = try #require(census.matches.first)
        #expect(CFEqual(kept, f.tracksBar))
    }

    @Test("the same window fails a census that walks into the table, which is what #1618 hit")
    func walkingIntoTheTableFails() {
        let f = Fixture()
        let result = AXHelpers.censusDescendantResult(of: f.window, role: kAXScrollBarRole as String,
            maxDepth: 32, runtime: runtime(f), requiresCompleteTraversal: true, batchingRoleAndChildren: true)
        guard case .failure = result else { Issue.record("expected the unpruned census to fail"); return }
    }
}
