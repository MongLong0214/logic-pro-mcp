import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #109: set_zoom now drives the writable Horizontal-Zoom AXSlider with a
/// read-back instead of an unmappable, unverifiable key command. The other
/// edit/nav key-command surfaces (undo/copy/… honest State B; select_all/
/// quantize/zoom_to_fit fail-loud) are unchanged and remain covered by
/// existing dispatcher tests.
@Suite("Issue109 zoom readback")
struct Issue109ZoomTests {
    private func zoomFixture(start: Double, description: String = "Horizontal Zoom") -> (builder: FakeAXRuntimeBuilder, app: AXUIElement, slider: AXUIElement) {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(7700)
        let window = b.element(7701)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        let slider = b.element(7702)
        b.setAttribute(slider, kAXRoleAttribute as String, kAXSliderRole as String)
        b.setAttribute(slider, kAXDescriptionAttribute as String, description)
        b.setAttribute(slider, kAXValueAttribute as String, start)
        b.setAttribute(slider, kAXMinValueAttribute as String, 0.0)
        b.setAttribute(slider, kAXMaxValueAttribute as String, 1.0)
        b.setChildren(window, [slider])
        return (b, app, slider)
    }

    private func obj(_ r: ChannelResult) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8))) as? [String: Any]
    }

    private func verticalFixture() -> (builder: FakeAXRuntimeBuilder, app: AXUIElement, slider: AXUIElement) {
        let f = zoomFixture(start: 0.18)
        let window = f.builder.element(7701), vertical = f.builder.element(7710)
        f.builder.setRole(window, kAXWindowRole as String)
        f.builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/issue1384.logicx/")
        let tracks = f.builder.element(7711), rail = f.builder.element(7712), header = f.builder.element(7713)
        let body = f.builder.element(7714), split = f.builder.element(7715), scroll = f.builder.element(7716)
        f.builder.setRole(tracks, kAXGroupRole as String)
        f.builder.setRole(body, kAXGroupRole as String)
        f.builder.setRole(split, kAXSplitGroupRole as String)
        f.builder.setRole(scroll, kAXScrollAreaRole as String)
        f.builder.setRole(rail, kAXListRole as String)
        f.builder.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        f.builder.setRole(header, kAXLayoutItemRole as String)
        f.builder.setChildren(header, [])
        f.builder.setChildren(rail, [header])
        f.builder.setChildren(scroll, [rail])
        f.builder.setChildren(split, [scroll])
        f.builder.setChildren(body, [split])
        let toolbar = f.builder.element(7717)
        f.builder.setRole(toolbar, kAXGroupRole as String)
        f.builder.setRole(vertical, kAXSliderRole as String)
        f.builder.setAttribute(vertical, kAXDescriptionAttribute as String, "Vertical Zoom")
        f.builder.setAttribute(vertical, kAXValueAttribute as String, 0.1)
        f.builder.setAttribute(vertical, kAXMinValueAttribute as String, 0.0)
        f.builder.setAttribute(vertical, kAXMaxValueAttribute as String, 1.0)
        f.builder.setAttribute(vertical, kAXWindowAttribute as String, window)
        f.builder.setAttributeSettable(vertical, kAXValueAttribute as String, true)
        f.builder.setChildren(vertical, [])
        f.builder.setChildren(toolbar, [f.slider, vertical])
        f.builder.setChildren(tracks, [toolbar, body])
        f.builder.setChildren(window, [tracks])
        return f
    }

    @Test("An explicit vertical zoom changes track height, not horizontal zoom")
    func verticalZoomTargetsOnlyTheActualVerticalControl() throws {
        let f = verticalFixture(), vertical = f.builder.element(7710)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "vertical-zoom-test"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try OperationTraceContext.$current.withValue(context) {
            let result = AccessibilityChannel.defaultSetZoomLevel(params: ["level": "8", "axis": "vertical"],
                runtime: f.builder.makeLogicRuntime(appElement: f.app))
            let body = try #require(obj(result))
            #expect(body["axis"] as? String == "vertical")
            #expect(body["state"] as? String == "A")
            #expect(f.builder.setCalls.count == 1)
            #expect(f.builder.setCalls.allSatisfy { $0.elementID == f.builder.elementID(vertical) })
            let horizontal = try #require((f.builder.attributeValue(f.slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue)
            let actual = try #require((f.builder.attributeValue(vertical, kAXValueAttribute as String) as? NSNumber)?.doubleValue)
            #expect(horizontal == 0.18)
            #expect(Float(actual) == Float(7.0 / 9.0))
        }
    }

    @Test("A zoom level cannot fall back to an unrelated zoom key command")
    func verticalZoomHasOnlyItsExpressibleNativeRoute() {
        #expect(ChannelRouter.routingTable["nav.set_zoom_level"] == [.accessibility])
    }

    @Test("Vertical zoom refuses incomplete, ambiguous, foreign or malformed controls without writing",
          arguments: ["missing", "duplicate", "editor", "parent", "document", "boolean", "nan", "range", "not_settable", "lease"])
    func verticalZoomRefusesUnsafeTargets(fault: String) throws {
        let f = verticalFixture(), b = f.builder
        let window = b.element(7701), vertical = b.element(7710), tracks = b.element(7711), toolbar = b.element(7717)
        switch fault {
        case "missing": b.setChildren(toolbar, [f.slider])
        case "duplicate":
            let duplicate = b.element(7720)
            b.setRole(duplicate, kAXSliderRole as String)
            b.setAttribute(duplicate, kAXDescriptionAttribute as String, "Vertical Zoom")
            b.setChildren(duplicate, [])
            b.setChildren(toolbar, [f.slider, vertical, duplicate])
        case "editor":
            let editor = b.element(7720)
            b.setRole(editor, kAXGroupRole as String)
            b.setChildren(toolbar, [f.slider])
            b.setChildren(editor, [vertical])
            b.setChildren(window, [tracks, editor])
        case "parent": b.setAttribute(vertical, kAXParentAttribute as String, f.app)
        case "document": b.removeAttribute(window, kAXDocumentAttribute as String)
        case "boolean": b.setAttribute(vertical, kAXValueAttribute as String, true)
        case "nan": b.setAttribute(vertical, kAXValueAttribute as String, Double.nan)
        case "range": b.setAttribute(vertical, kAXMaxValueAttribute as String, 100.0)
        case "not_settable": b.setAttributeSettable(vertical, kAXValueAttribute as String, false)
        default: break
        }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { fault != "lease" })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: b.makeLogicRuntime(appElement: f.app))))
            #expect(body["state"] as? String == "C")
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(!attempted)
            #expect(b.setCalls.isEmpty)
            #expect(b.allActionCalls.isEmpty)
        }
    }

    @Test("Vertical zoom does not infer success from a setter acknowledgment")
    func verticalZoomRequiresActualReadback() throws {
        let f = verticalFixture()
        let runtime = f.builder.makeLogicRuntime(appElement: f.app,
            setAttributeHandler: { _, _, _ in true }, performActionHandler: nil)
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: runtime)))
            #expect(body["state"] as? String == "B")
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(attempted)
            #expect(body["observed"] as? Double == 0.1)
        }
    }

    @Test("Vertical zoom dispatch preserves the axis and cannot use a horizontal fallback")
    func verticalZoomDispatcherRoute() async throws {
        let router = ChannelRouter(), ax = MockChannel(id: .accessibility), keys = MockChannel(id: .midiKeyCommands)
        await router.register(ax)
        await router.register(keys)
        for (level, expected) in [("in", "8"), ("out", "2"), ("5", "5")] {
            _ = await NavigateDispatcher.handle(command: "set_zoom",
                params: ["level": .string(level), "axis": .string("vertical")], router: router, cache: StateCache())
            let last = try #require(await ax.executedOps.last)
            #expect(last.0 == "nav.set_zoom_level")
            #expect(last.1 == ["level": expected, "axis": "vertical"])
        }
        #expect(await keys.executedOps.isEmpty)
        let failedRouter = ChannelRouter()
        let absentAX = MockChannel(id: .accessibility, notSent: "native slider unavailable")
        await failedRouter.register(absentAX)
        await failedRouter.register(keys)
        let result = await NavigateDispatcher.handle(command: "set_zoom",
            params: ["level": .string("in"), "axis": .string("vertical")], router: failedRouter, cache: StateCache())
        let failed = try #require(result.isError)
        #expect(failed)
        #expect(await keys.executedOps.isEmpty)
    }

    @Test("Invalid axes and unsupported vertical fit never reach a channel")
    func verticalZoomDispatcherRejectsMalformedAxis() async throws {
        let router = ChannelRouter(), ax = MockChannel(id: .accessibility), keys = MockChannel(id: .midiKeyCommands)
        await router.register(ax)
        await router.register(keys)
        let cases: [[String: Value]] = [
            ["level": .string("8"), "axis": .bool(true)],
            ["level": .string("8"), "axis": .string("diagonal")],
            ["level": .string("fit"), "axis": .string("vertical")],
            ["direction": .string("fit"), "axis": .string("vertical")],
            ["axis": .string("vertical")],
        ]
        for params in cases {
            let result = await NavigateDispatcher.handle(command: "set_zoom", params: params, router: router, cache: StateCache())
            let failed = try #require(result.isError)
            #expect(failed)
        }
        #expect(await ax.executedOps.isEmpty)
        #expect(await keys.executedOps.isEmpty)
    }

    @Test("Vertical zoom never certifies a write after project loss or a negative native acknowledgment",
          arguments: ["project", "ack"])
    func verticalZoomPostWriteUncertainty(fault: String) throws {
        let f = verticalFixture(), b = f.builder
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { element, attribute, value in
            b.setAttribute(element, attribute, value)
            if fault == "project" {
                b.setAttribute(b.element(7701), kAXDocumentAttribute as String, "file:///tmp/foreign.logicx/")
            }
            return fault != "ack"
        }, performActionHandler: nil)
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: runtime)))
            #expect(body["state"] as? String == "B")
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(attempted)
            #expect(b.allActionCalls.isEmpty)
        }
    }

    @Test("An already verified vertical level is a read-only no-op")
    func verticalZoomAlreadyAtTargetDoesNotWrite() throws {
        let f = verticalFixture()
        f.builder.setAttribute(f.builder.element(7710), kAXValueAttribute as String, 7.0 / 9.0)
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: f.builder.makeLogicRuntime(appElement: f.app))))
            #expect(body["state"] as? String == "A")
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(!attempted)
            #expect(f.builder.setCalls.isEmpty)
        }
    }

    @Test("A common outer group does not turn an editor slider into a Tracks control")
    func verticalZoomRefusesWrappedEditor() throws {
        let f = verticalFixture(), b = f.builder
        let window = b.element(7701), vertical = b.element(7710), tracks = b.element(7711)
        let editor = b.element(7720), outer = b.element(7721)
        b.setRole(editor, kAXGroupRole as String)
        b.setRole(outer, kAXGroupRole as String)
        b.setChildren(b.element(7717), [f.slider])
        b.setChildren(editor, [vertical])
        b.setChildren(outer, [tracks, editor])
        b.setChildren(window, [outer])
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: b.makeLogicRuntime(appElement: f.app))))
            #expect(body["state"] as? String == "C")
            #expect(b.setCalls.isEmpty)
        }
    }

    @Test("An unresolved matching competitor is not evidence of a unique slider")
    func verticalZoomRefusesUnreadCompetitor() throws {
        let f = verticalFixture(), b = f.builder
        let duplicate = b.element(7720)
        b.setRole(duplicate, kAXSliderRole as String)
        b.setAttribute(duplicate, kAXDescriptionAttribute as String, "Vertical Zoom")
        b.setChildren(duplicate, [])
        b.setChildren(b.element(7717), [f.slider, b.element(7710), duplicate])
        b.removeAttribute(duplicate, kAXParentAttribute as String)
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: b.makeLogicRuntime(appElement: f.app))))
            #expect(body["state"] as? String == "C")
            #expect(b.setCalls.isEmpty)
        }
    }

    private final class ZoomWriteFlag: @unchecked Sendable { var issued = false }

    @Test("Native one-Float-unit readback rounding is bounded; a larger difference stays unverified", arguments: [1, 2])
    func verticalZoomBoundsNativeFloatPrecision(units: Int) throws {
        let f = verticalFixture(), b = f.builder
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { element, attribute, _ in
            var actual = Float(7.0 / 9.0)
            for _ in 0..<units { actual = actual.nextDown }
            b.setAttribute(element, attribute, Double(actual))
            return true
        }, performActionHandler: nil)
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: runtime)))
            #expect(body["state"] as? String == (units == 1 ? "A" : "B"))
            let actual = try #require(body["observed"] as? Double)
            #expect(actual < 7.0 / 9.0)
        }
    }

    @Test("Level 4 as Logic 13.0 reads it back, one Float step above 3/9, is confirmed")
    func verticalZoomLevelFourLands() throws {
        let f = verticalFixture(), b = f.builder
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { element, attribute, _ in
            b.setAttribute(element, attribute, 0.3333333730697632)
            return true
        }, performActionHandler: nil)
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "4", "axis": "vertical"], runtime: runtime)))
            #expect(body["state"] as? String == "A")
            #expect(body["observed"] as? Double == 0.3333333730697632)
        }
    }

    @Test("Actual native nested split groups retain the same original Tracks area")
    func verticalZoomAcceptsContiguousNativeSplitChain() throws {
        let f = verticalFixture(), b = f.builder
        let extraSplit = b.element(7718)
        b.setRole(extraSplit, kAXSplitGroupRole as String)
        b.setChildren(extraSplit, [b.element(7715)])
        b.setChildren(b.element(7714), [extraSplit])
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: b.makeLogicRuntime(appElement: f.app))))
            #expect(body["state"] as? String == "A")
            #expect(b.setCalls.count == 1)
            #expect(b.setCalls.allSatisfy { $0.elementID == b.elementID(b.element(7710)) })
        }
    }

    @Test("Final identity discovery cannot certify an earlier, now stale value")
    func verticalZoomRejectsValueChangedDuringFinalDiscovery() throws {
        let f = verticalFixture(), b = f.builder, issued = ZoomWriteFlag()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, attribute in
            if issued.issued, CFEqual(element, b.element(7710)), attribute == (kAXDescriptionAttribute as String) {
                b.setAttribute(b.element(7710), kAXValueAttribute as String, 0.4)
            }
            return nil
        }, setAttributeHandler: { element, attribute, value in
            b.setAttribute(element, attribute, value)
            issued.issued = true
            return true
        }, performActionHandler: nil)
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        try OperationTraceContext.$current.withValue(context) {
            let body = try #require(obj(AccessibilityChannel.defaultSetZoomLevel(
                params: ["level": "8", "axis": "vertical"], runtime: runtime)))
            #expect(issued.issued)
            #expect(body["state"] as? String == "B")
            #expect(body["observed"] as? Double == 0.4)
        }
    }

    // #904: fixed values read from the installed Logic 12.3 (6674)
    // Logic.framework/Resources/Localizable.strings key `Horizontal Zoom`.
    // These are independent test inputs, not the policy's current label list.
    // The en/ko/ja/de Arrange AXSlider descriptions are corroborated by the
    // archived 2026-09-05 and 2026-09-12 navigation-free censuses. The other
    // six inputs are corpus-derived synthetic controls, NOT native readings.
    // ControllerAssignments.strings aGM-qO-ZOT.title has equivalent values;
    // these tests do not establish which key the actual slider calls.
    private static let horizontalZoomRows: [(String, String)] = [
        ("en", "Horizontal Zoom"),
        ("ko", "수평 확대/축소"),
        ("ja", "横方向にズーム"),
        ("de", "Horizontal-Zoom"),
        ("es", "Zoom horizontal"),
        ("fr", "Zoom horizontal"),
        ("it", "Zoom orizzontale"),
        ("pt", "Zoom horizontal"),
        ("zh_CN", "水平缩放"),
        ("zh_TW", "水平縮放"),
    ]

    /// The Tracks area with its own two sliders, behind an open Piano Roll whose slider has the
    /// same name and comes first in the window (both measured on Logic 13.0, 2026-12-22).
    private func horizontalFixture(
        description: String = "Horizontal Zoom"
    ) -> (builder: FakeAXRuntimeBuilder, app: AXUIElement, slider: AXUIElement, editorSlider: AXUIElement) {
        let f = verticalFixture(), b = f.builder
        let window = b.element(7701), editor = b.element(7730), bar = b.element(7731), other = b.element(7732)
        for slider in [f.slider, other] {
            b.setRole(slider, kAXSliderRole as String)
            b.setAttribute(slider, kAXDescriptionAttribute as String, description)
            b.setAttribute(slider, kAXValueAttribute as String, 0.18)
            b.setAttribute(slider, kAXMinValueAttribute as String, 0.0)
            b.setAttribute(slider, kAXMaxValueAttribute as String, 1.0)
            b.setAttribute(slider, kAXWindowAttribute as String, window)
            b.setAttributeSettable(slider, kAXValueAttribute as String, true)
            b.setChildren(slider, [])
        }
        b.setRole(editor, kAXGroupRole as String)
        b.setRole(bar, kAXGroupRole as String)
        b.setChildren(bar, [other])
        b.setChildren(editor, [bar])
        b.setChildren(window, [editor, b.element(7711)])
        return (b, f.app, f.slider, other)
    }

    private func setHorizontal(_ params: [String: String], _ b: FakeAXRuntimeBuilder, _ app: AXUIElement) -> ChannelResult {
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true })
        return OperationTraceContext.$current.withValue(context) {
            AccessibilityChannel.defaultSetZoomLevel(params: params, runtime: b.makeLogicRuntime(appElement: app))
        }
    }

    private func value(_ b: FakeAXRuntimeBuilder, _ slider: AXUIElement) throws -> Double {
        try #require((b.attributeValue(slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue)
    }

    /// Old code took the first slider of that name in the window: here the Piano Roll's.
    @Test("horizontal zoom writes the Tracks area's slider, not an editor's of the same name",
          arguments: horizontalZoomRows)
    func horizontalZoomWritesTheTracksSlider(locale: String, description: String) throws {
        let f = horizontalFixture(description: description)
        let result = setHorizontal(["level": "8"], f.builder, f.app)
        #expect(result.isSuccess, "\(locale): \(result.message)")
        #expect(f.builder.setCalls.count == 1)
        #expect(f.builder.setCalls.allSatisfy { $0.elementID == f.builder.elementID(f.slider) })
        #expect(abs(try value(f.builder, f.slider) - 7.0 / 9.0) < 0.001)
        #expect(try value(f.builder, f.editorSlider) == 0.18)
        let reply = try #require(obj(result))
        #expect(reply["state"] as? String == "A")
        #expect(reply["axis"] as? String == "horizontal")
        #expect(reply["verify_source"] as? String == "ax_zoom_slider")
    }

    @Test("horizontal zoom maps level 1 to fully out and 10 to fully in")
    func horizontalZoomLevelMapping() throws {
        for (level, expected) in [(1, 0.0), (10, 1.0), (5, 4.0 / 9.0)] {
            let f = horizontalFixture()
            _ = setHorizontal(["level": String(level)], f.builder, f.app)
            #expect(abs(try value(f.builder, f.slider) - expected) < 0.001, "level \(level)")
        }
    }

    @Test("horizontal zoom writes nothing without its own slider in the Tracks area",
          arguments: ["missing", "vertical_only", "wrong_role"])
    func horizontalZoomRefusesWithoutItsSlider(fault: String) throws {
        let f = horizontalFixture(), b = f.builder
        switch fault {
        case "missing": b.setChildren(b.element(7717), [])
        case "vertical_only": b.setChildren(b.element(7717), [b.element(7710)])
        default: b.setRole(f.slider, kAXButtonRole as String)
        }
        let result = setHorizontal(["level": "8"], b, f.app)
        #expect(!result.isSuccess)
        #expect(b.setCalls.isEmpty)
        #expect(b.allActionCalls.isEmpty)
    }

    @Test("a malformed level or axis is refused before any write", arguments: [
        ["level": "0"], ["level": "11"], ["level": "-1"], ["level": "abc"], ["level": ""], [:],
        ["level": "8", "axis": "diagonal"],
    ])
    func malformedZoomIsRefused(params: [String: String]) throws {
        let f = horizontalFixture()
        let result = setHorizontal(params, f.builder, f.app)
        #expect(!result.isSuccess)
        #expect(try #require(obj(result))["error"] as? String == "invalid_params")
        #expect(f.builder.setCalls.isEmpty)
    }
}
