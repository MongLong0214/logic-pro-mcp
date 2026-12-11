@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #1606: the rail-group test reads the selection before the roles of a group's children, so a
// group with no selection costs one read. The answer is unchanged.

@Suite("Issue1606 rail group read order")
struct Issue1606RailGroupReadOrderTests {
    private final class Counter: @unchecked Sendable {
        var childRoleReads = 0
    }

    @Test("a group with no selection is rejected without reading its children's roles")
    func unselectedGroupSkipsChildRoles() {
        let b = FakeAXRuntimeBuilder()
        let group = b.element(1_606_400)
        b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        let rows = (0..<6).map { b.element(1_606_410 + $0) }
        for row in rows { b.setAttribute(row, kAXRoleAttribute as String, kAXLayoutItemRole as String) }
        b.setChildren(group, rows)
        let state = Counter()
        let runtime = b.makeLogicRuntime(
            attributeValueHandler: { element, attribute in
                if attribute == kAXRoleAttribute as String, rows.contains(where: { CFEqual($0, element) }) {
                    state.childRoleReads += 1
                }
                return nil
            },
            setAttributeHandler: nil, performActionHandler: nil)
        #expect(!AXLogicProElements.isTrackHeadersGroup(group, runtime: runtime.ax))
        #expect(state.childRoleReads == 0)
    }

    @Test("a group whose selected child is one of its rows is still the rail")
    func selectedRowGroupIsRail() {
        let b = FakeAXRuntimeBuilder()
        let group = b.element(1_606_500)
        let rows = (0..<3).map { b.element(1_606_510 + $0) }
        for row in rows { b.setAttribute(row, kAXRoleAttribute as String, kAXLayoutItemRole as String) }
        b.setChildren(group, rows)
        b.setAttribute(group, kAXSelectedChildrenAttribute as String, [rows[1]])
        let runtime = b.makeLogicRuntime()
        #expect(AXLogicProElements.isTrackHeadersGroup(group, runtime: runtime.ax))
    }
}
