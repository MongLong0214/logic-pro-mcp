@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #1606: on Logic 13.0 the header fader had already moved when AXIncrement returned (368 of 368
// measured steps). A detent step or a fine write that moved toward the target without reaching it
// now takes that read as is; reaching the target, no movement or no read still settles, and the
// final verification is unchanged.

@Suite("Issue1606 immediate step read")
struct Issue1606ImmediateStepReadTests {
    private final class Slider: @unchecked Sendable {
        var value: Double
        var reads = 0
        var childRoleReads = 0
        /// When set, the read right after each increment returns this once (a value in transit).
        var transientAfterIncrement: Double?
        var pendingTransient: Double?
        init(value: Double) { self.value = value }
    }

    private func run(start: Double, value: Double = 0.5, slider state: Slider? = nil) throws -> (body: [String: Any], state: Slider, target: Double) {
        let range = AXValueExtractors.SliderRange(min: 0, max: 200)
        let target = AXValueExtractors.logicMixerFaderContractToRaw(value, range: range).rounded()
        let state = state ?? Slider(value: start)
        let b = FakeAXRuntimeBuilder()
        let app = b.element(1_606_300), window = b.element(1_606_301)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        let rail = b.element(1_606_310)
        b.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
        b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        let header = b.element(1_606_320), slider = b.element(1_606_321)
        b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(slider, kAXRoleAttribute as String, kAXSliderRole as String)
        b.setAttribute(slider, kAXDescriptionAttribute as String, "Volume")
        b.setAttribute(slider, kAXMinValueAttribute as String, 0.0)
        b.setAttribute(slider, kAXMaxValueAttribute as String, 200.0)
        b.setChildren(header, [slider]); b.setChildren(rail, [header]); b.setChildren(window, [rail])
        let runtime = b.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: { element, attribute in
                guard CFEqual(element, slider), attribute == kAXValueAttribute as String else { return nil }
                state.reads += 1
                if let transient = state.pendingTransient {
                    state.pendingTransient = nil
                    return .some(NSNumber(value: transient) as AnyObject)
                }
                return .some(NSNumber(value: state.value) as AnyObject)
            },
            setAttributeHandler: { element, _, _ in
                // An AXValue write moves one raw unit toward the written value.
                guard CFEqual(element, slider) else { return false }
                if state.value < target { state.value += 1 } else if state.value > target { state.value -= 1 }
                return true
            },
            performActionHandler: { element, action in
                guard CFEqual(element, slider) else { return false }
                // Applied before the action returns, as measured on Logic 13.0.
                state.value += action == kAXIncrementAction as String ? 10 : -10
                state.pendingTransient = state.transientAfterIncrement
                return true
            })
        let result = AccessibilityChannel.defaultSetMixerValue(
            params: ["index": "0", "value": String(value)], target: .volume, runtime: runtime,
            sleep: { _ in }, uptime: { 0 })
        let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        return (body, state, target)
    }

    @Test("a detent step that moved short of the target is read once")
    func detentStepReadOnce() throws {
        // Five detents below the target: four steps fall short of it, the fifth lands on it.
        let range = AXValueExtractors.SliderRange(min: 0, max: 200)
        let target = AXValueExtractors.logicMixerFaderContractToRaw(0.5, range: range).rounded()
        let (body, state, _) = try run(start: target - 50)
        #expect(body["state"] as? String == "A")
        #expect(body["nudge_steps"] as? Int == 5)
        #expect(body["observed_raw"] as? Double == target)
        // Opening reads (before value, start) 2, four short steps 1 each, the landing step settles
        // (read, confirm) 2, the fine guard 1, the final verification at least 2.
        #expect(state.reads <= 11, "slider value read \(state.reads) times")
    }

    @Test("fine writes that move short of the target are read once each")
    func fineWriteReadOnce() throws {
        let range = AXValueExtractors.SliderRange(min: 0, max: 200)
        let target = AXValueExtractors.logicMixerFaderContractToRaw(0.5, range: range).rounded()
        // Four raw units below: no detent step (it would cross further than it is), four fine writes.
        let (body, state, _) = try run(start: target - 4)
        #expect(body["state"] as? String == "A")
        #expect(body["fine_steps"] as? Int == 4)
        #expect(body["observed_raw"] as? Double == target)
        // Opening reads 2, nudge: one step crossing (read, confirm) then a reverse step (read,
        // confirm), so the count is bounded rather than exact; fine writes: three short ones read
        // once plus the loop guard, the landing one settles.
        #expect(state.reads <= 22, "slider value read \(state.reads) times")
    }

    @Test("a step whose immediate read is past the target still settles before the landing is chosen")
    func crossingStepStillSettles() throws {
        let range = AXValueExtractors.SliderRange(min: 0, max: 200)
        let target = AXValueExtractors.logicMixerFaderContractToRaw(0.5, range: range).rounded()
        let state = Slider(value: target - 20)
        // The read right after each increment is a value in transit far past the target.
        state.transientAfterIncrement = target + 30
        let (body, _, _) = try run(start: target - 20, slider: state)
        #expect(body["state"] as? String == "A")
        #expect(body["observed_raw"] as? Double == target)
    }

    @Test("a group with no selection is rejected without reading its children's roles")
    func unselectedGroupSkipsChildRoles() {
        let b = FakeAXRuntimeBuilder()
        let group = b.element(1_606_400)
        b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        let rows = (0..<6).map { b.element(1_606_410 + $0) }
        for row in rows { b.setAttribute(row, kAXRoleAttribute as String, kAXLayoutItemRole as String) }
        b.setChildren(group, rows)
        let state = Slider(value: 0)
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
