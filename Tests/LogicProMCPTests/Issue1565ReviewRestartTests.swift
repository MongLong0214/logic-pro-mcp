@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1677 review (restart) round 1: CB-01 to CB-04, on the fake AX runtime.
@Suite("#1565 review restart round 1", .serialized)
struct Issue1565ReviewRestartTests {
    private static func body(_ result: ChannelResult) throws -> [String: Any] {
        let data = try #require(result.message.data(using: .utf8))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A bar: `role`, described "Control Bar" when `labelled`, holding Play/Record checkboxes and a
    /// Tempo slider.
    private static func makeBar(_ b: FakeAXRuntimeBuilder, _ bar: AXUIElement, role: String, labelled: Bool,
                                playing: Bool, tempo: Double, ids: Int) {
        b.setRole(bar, role)
        if labelled { b.setAttribute(bar, kAXDescriptionAttribute as String, "Control Bar") }
        var controls: [AXUIElement] = []
        for (offset, label) in ["Play", "Record"].enumerated() {
            let control = b.element(ids + offset)
            b.setRole(control, kAXCheckBoxRole as String)
            b.setAttribute(control, kAXDescriptionAttribute as String, label)
            b.setAttribute(control, kAXValueAttribute as String, label == "Play" && playing ? 1 : 0)
            b.setChildren(control, [])
            controls.append(control)
        }
        let slider = b.element(ids + 2)
        b.setRole(slider, kAXSliderRole as String)
        b.setAttribute(slider, kAXDescriptionAttribute as String, "Tempo")
        b.setAttribute(slider, kAXValueAttribute as String, tempo)
        b.setChildren(slider, [])
        controls.append(slider)
        b.setChildren(bar, controls)
    }

    /// `failing` answers AXChildren with -25200 in both read forms; a batch on any element of
    /// `batchFailing` fails as a whole, which sends the Control Bar census to its scalar retry.
    private static func runtime(_ b: FakeAXRuntimeBuilder, app: AXUIElement, failing: [AXUIElement],
                                batchFailing: [AXUIElement] = []) throws -> AXLogicProElements.Runtime {
        let failure = AXHelpers.AXStatusError(raw: AXError.failure.rawValue)
        var status = AXError.failure
        let embedded = try #require(AXValueCreate(.axError, &status))
        let fails: @Sendable (AXUIElement) -> Bool = { e in failing.contains { CFEqual($0, e) } }
        let base = b.makeAXRuntime(appElement: app,
            childrenResultHandler: { fails($0) ? .failure(failure) : nil },
            setAttributeHandler: { _, _, _ in false }, performActionHandler: { _, _ in false })
        let ax = AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { element, attributes in
                if batchFailing.contains(where: { CFEqual($0, element) }) {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return .success(attributes.map { attribute -> AnyObject in
                    if attribute == kAXChildrenAttribute as String {
                        return fails(element) ? embedded : base.children(element) as NSArray
                    }
                    return base.attributeValue(element, attribute) ?? NSNull()
                })
            })
        return AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax)
    }

    // MARK: CB-01

    @Test("a nested Control Bar toolbar wins over an unrelated direct toolbar, batched or scalar",
          arguments: [false, true])
    func nestedToolbarIsFoundInBothPasses(batchFails: Bool) throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_000), window = b.element(160_001)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setRole(window, kAXWindowRole as String)
        let decoy = b.element(160_010)
        Self.makeBar(b, decoy, role: kAXToolbarRole as String, labelled: false, playing: false, tempo: 90, ids: 160_011)
        let container = b.element(160_020), bar = b.element(160_021)
        b.setRole(container, kAXGroupRole as String); b.setChildren(container, [bar])
        Self.makeBar(b, bar, role: kAXToolbarRole as String, labelled: true, playing: true, tempo: 137, ids: 160_022)
        let browser = b.element(160_030), scroll = b.element(160_031), table = b.element(160_032)
        let row = b.element(160_033), cell = b.element(160_034), button = b.element(160_035)
        b.setRole(browser, kAXGroupRole as String); b.setChildren(browser, [scroll])
        b.setRole(scroll, kAXScrollAreaRole as String); b.setChildren(scroll, [table])
        b.setRole(table, kAXTableRole as String); b.setChildren(table, [row])
        b.setRole(row, kAXRowRole as String); b.setChildren(row, [cell])
        b.setRole(cell, kAXCellRole as String); b.setChildren(cell, [button])
        b.setRole(button, kAXButtonRole as String)
        b.setChildren(window, [decoy, browser, container])
        let runtime = try Self.runtime(b, app: app, failing: [button], batchFailing: batchFails ? [decoy] : [])

        let state = AccessibilityChannel.defaultGetTransportState(runtime: runtime)
        #expect(state.isSuccess)
        let stateBody = try Self.body(state)
        let playing = try #require(stateBody["isPlaying"] as? Bool)
        #expect(playing, "the decoy toolbar reports stopped; only the nested bar reports playing")
        let tempo = AccessibilityChannel.defaultGetObservedTempo(runtime: runtime)
        #expect(tempo.isSuccess)
        #expect(try Self.body(tempo)["tempo"] as? Double == 137)
    }

    private final class Countdown: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int
        init(_ left: Int) { self.left = left }
        func take() -> Bool { lock.withLock { left -= 1; return left >= 0 } }
    }

    @Test("an element that is gone before its name is read asks for a new lookup; one that stays gone is refused",
          arguments: [(1, true), (2, true), (1_000, false)])
    func vanishedElementIsLookedUpAgain(times: Int, answers: Bool) throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_050), window = b.element(160_051), bar = b.element(160_060)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setRole(window, kAXWindowRole as String)
        Self.makeBar(b, bar, role: kAXGroupRole as String, labelled: true, playing: true, tempo: 137, ids: 160_061)
        b.setChildren(window, [bar])
        let base = try Self.runtime(b, app: app, failing: []).ax, gone = Countdown(times)
        let read = try #require(base.attributeValueResult)
        let ax = AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult,
            attributeValueResult: { element, attribute in
                if CFEqual(element, bar), attribute == kAXDescriptionAttribute as String, gone.take() {
                    return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                }
                return read(element, attribute)
            },
            attributeValuesResult: base.attributeValuesResult)
        let state = AccessibilityChannel.defaultGetTransportState(
            runtime: AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax))
        let body = try Self.body(state)
        if answers {
            #expect(state.isSuccess)
            let playing = try #require(body["isPlaying"] as? Bool)
            #expect(playing)
        } else {
            #expect(!state.isSuccess)
            #expect(body["isPlaying"] == nil)
            #expect(body["control_bar_refusal"] as? String == "candidate_description_unread:-25202")
        }
    }

    // MARK: CB-02

    @Test("two qualifying bars refuse as ambiguous: no legacy answer and no cache write")
    func ambiguityRefuses() throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_100), window = b.element(160_101)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setRole(window, kAXWindowRole as String)
        let decoy = b.element(160_110), first = b.element(160_120), second = b.element(160_130)
        Self.makeBar(b, decoy, role: kAXToolbarRole as String, labelled: false, playing: false, tempo: 90, ids: 160_111)
        Self.makeBar(b, first, role: kAXGroupRole as String, labelled: true, playing: true, tempo: 137, ids: 160_121)
        Self.makeBar(b, second, role: kAXGroupRole as String, labelled: true, playing: true, tempo: 137, ids: 160_131)
        b.setChildren(window, [decoy, first, second])
        let runtime = try Self.runtime(b, app: app, failing: [])

        for result in [AccessibilityChannel.defaultGetTransportState(runtime: runtime),
                       AccessibilityChannel.defaultGetObservedTempo(runtime: runtime)] {
            #expect(!result.isSuccess)
            let body = try Self.body(result)
            #expect(body["state"] as? String == "C")
            #expect(body["control_bar_refusal"] as? String == "ambiguous_control_bar")
            #expect(body["isPlaying"] == nil && body["tempo"] == nil)
        }
        let cache = AXLogicProElements.ControlBarCache()
        #expect(AXLogicProElements.periodicControlBar(in: window, runtime: runtime.ax, cache: cache) == nil)
        #expect(cache.get() == nil)
    }

    @Test("a complete census that finds no Control Bar still allows the legacy container")
    func genuineAbsenceKeepsLegacy() throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_200), window = b.element(160_201), toolbar = b.element(160_210)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setRole(window, kAXWindowRole as String)
        Self.makeBar(b, toolbar, role: kAXToolbarRole as String, labelled: false, playing: true, tempo: 120, ids: 160_211)
        b.setChildren(window, [toolbar])
        let runtime = try Self.runtime(b, app: app, failing: [])
        guard case .absent = AXLogicProElements.controlBarResolution(runtime: runtime) else {
            Issue.record("a census that found nothing is not a refusal"); return
        }
        #expect(AccessibilityChannel.defaultGetTransportState(runtime: runtime).isSuccess)
    }

    // MARK: CB-03

    @Test("the probe reports the path the walk took to the failing element, through a shared parent")
    func probeReportsTheTraversedPath() throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_300), window = b.element(160_301)
        let a = b.element(160_310), p = b.element(160_311), failing = b.element(160_312)
        b.setRole(a, kAXGroupRole as String); b.setChildren(a, [p])
        b.setRole(p, kAXGroupRole as String); b.setChildren(p, [failing])
        b.setRole(failing, kAXGroupRole as String)
        b.setChildren(window, [a, p])
        let runtime = try Self.runtime(b, app: app, failing: [failing])
        let passes = try #require(ControlBarCensusProbe.report(window: window, runtime: runtime.ax)["passes"]
            as? [[String: Any]])
        let batched = try #require(passes.first { $0["pass"] as? String == "batched" })
        #expect(batched["last_element_path"] as? String == "AXWindow/AXGroup[0]/AXGroup[0]/AXGroup[0]")
        let edge = try #require(batched["stopped_edge"] as? [String: Any])
        #expect(edge["parent_path"] as? String == "AXWindow/AXGroup[0]/AXGroup[0]")
        #expect(edge["child_index"] as? Int == 0)
        let aborts = try #require(batched["aborts"] as? [[String: Any]])
        #expect(aborts.first?["depth"] as? Int == 3)
    }

    // MARK: CB-04

    @Test("the release comparison repeats a repeated handle as 3.22.1 did; the census does not")
    func releaseComparisonDoesNotDeduplicate() throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_400), window = b.element(160_401), group = b.element(160_402)
        b.setRole(group, kAXGroupRole as String); b.setChildren(group, [])
        b.setChildren(window, [group, group])
        let runtime = try Self.runtime(b, app: app, failing: [])
        let passes = try #require(ControlBarCensusProbe.report(window: window, runtime: runtime.ax)["passes"]
            as? [[String: Any]])
        let released = try #require(passes.first { $0["pass"] as? String == "batched_whole_window" })
        let census = try #require(passes.first { $0["pass"] as? String == "batched" })
        #expect(released["role_reads"] as? Int == 2)
        #expect(census["role_reads"] as? Int == 1)
    }

    // MARK: Round 2 — CB-05

    private final class Presses: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    @Test("a refused Control Bar lookup presses nothing: not the decoy toolbar's Cycle button")
    func refusedLookupPressesNothing() throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_500), window = b.element(160_501)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setRole(window, kAXWindowRole as String)
        let first = b.element(160_510), container = b.element(160_520), second = b.element(160_521)
        Self.makeBar(b, first, role: kAXGroupRole as String, labelled: true, playing: false, tempo: 120, ids: 160_511)
        b.setRole(container, kAXGroupRole as String); b.setChildren(container, [second])
        Self.makeBar(b, second, role: kAXToolbarRole as String, labelled: true, playing: false, tempo: 120, ids: 160_522)
        let decoy = b.element(160_530), cycle = b.element(160_531)
        b.setRole(decoy, kAXToolbarRole as String); b.setChildren(decoy, [cycle])
        b.setRole(cycle, kAXButtonRole as String); b.setChildren(cycle, [])
        b.setAttribute(cycle, kAXTitleAttribute as String, "Cycle")
        b.setChildren(window, [decoy, first, container])
        let presses = Presses()
        let base = b.makeAXRuntime(appElement: app,
            setAttributeHandler: { _, attribute, _ in presses.add("set \(attribute)"); return false },
            performActionHandler: { _, action in presses.add(action); return true })
        let ax = AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { element, attributes in
                .success(attributes.map { attribute -> AnyObject in
                    if attribute == kAXChildrenAttribute as String { return base.children(element) as NSArray }
                    return base.attributeValue(element, attribute) ?? NSNull()
                })
            })
        let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax)

        for name in ["Cycle", "Metronome", "CountIn", "Play"] {
            let result = AccessibilityChannel.defaultToggleTransportButton(named: name, runtime: runtime)
            #expect(!result.isSuccess)
            let body = try Self.body(result)
            #expect(body["state"] as? String == "C")
            #expect(body["control_bar_refusal"] as? String == "ambiguous_control_bar")
        }
        let range = AccessibilityChannel.defaultSetCycleRange(params: ["start": "1", "end": "5"], runtime: runtime,
            runFallback: { _, _ in presses.add("fallback"); return true })
        #expect(try Self.body(range)["control_bar_refusal"] as? String == "ambiguous_control_bar")
        #expect(AXLogicProElements.getTransportBar(runtime: runtime) == nil)
        #expect(presses.all.isEmpty)
    }

    // MARK: Round 2 — CB-06

    @Test("the probe returns current results first; a runaway release comparison stops on its budget")
    func releaseComparisonIsBounded() throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_600), window = b.element(160_601)
        var level = window
        for depth in 0..<12 {
            let child = b.element(160_610 + depth)
            b.setRole(child, kAXGroupRole as String)
            b.setChildren(level, [child, child])
            level = child
        }
        b.setChildren(level, [])
        let runtime = try Self.runtime(b, app: app, failing: [])
        let started = Date()
        let passes = try #require(ControlBarCensusProbe.report(window: window, runtime: runtime.ax,
            comparisonStepBudget: 1_000)["passes"] as? [[String: Any]])
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(passes.compactMap { $0["pass"] as? String } == ["batched", "scalar", "batched_whole_window"])
        for current in passes.prefix(2) {
            let completed = try #require(current["completed"] as? Bool)
            #expect(completed)
        }
        let comparison = try #require(passes.last)
        #expect(comparison["truncated"] as? String == "step_budget")
        let compared = try #require(comparison["completed"] as? Bool)
        #expect(!compared)
    }

    // MARK: Round 2 — CB-03

    @Test("the probe path follows the walk: window children [P, P] stop under index 0")
    func probePathUsesTheWalksOwnTrail() throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(160_700), window = b.element(160_701)
        let p = b.element(160_710), failing = b.element(160_711)
        b.setRole(p, kAXGroupRole as String); b.setChildren(p, [failing])
        b.setRole(failing, kAXGroupRole as String)
        b.setChildren(window, [p, p])
        let runtime = try Self.runtime(b, app: app, failing: [failing])
        let passes = try #require(ControlBarCensusProbe.report(window: window, runtime: runtime.ax)["passes"]
            as? [[String: Any]])
        let batched = try #require(passes.first { $0["pass"] as? String == "batched" })
        #expect(batched["last_element_path"] as? String == "AXWindow/AXGroup[0]/AXGroup[0]")
        let edge = try #require(batched["stopped_edge"] as? [String: Any])
        #expect(edge["parent_path"] as? String == "AXWindow/AXGroup[0]")
        let scalar = try #require(passes.first { $0["pass"] as? String == "scalar" })
        #expect(scalar["last_element_path"] as? String == "AXWindow/AXGroup[0]/AXGroup[0]")
    }
}
