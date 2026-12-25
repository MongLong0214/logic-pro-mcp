@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// These witnesses establish explicit command registration/routing only. No server
// or native channel starts; mock envelopes do not prove capture or UI restoration.
@Suite("#1118 explicit marker capture reaches its dedicated route", .serialized)
struct Issue1118MarkerCaptureReachabilityTests {
    @Test func publicCaptureReachesTheRouterWithoutStartingNativeChannels() async throws {
        let handlers = await LogicProServer(pollerRuntime: .fastTest).makeHandlers()
        let result = await handlers.callTool(.init(
            name: "logic_navigate",
            arguments: ["command": .string("capture_markers"), "params": .object([:])]
        ))
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        let failed = try #require(result.isError)
        #expect(failed)
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "channels_exhausted")
        #expect(body["operation"] as? String == "nav.capture_markers")
    }

    @Test(arguments: ["A", "C"])
    func dispatcherForwardsOneCaptureHopAndPreservesItsEnvelope(state: String) async throws {
        let envelope = state == "A"
            ? HonestContract.encodeStateA(extras: [
                "operation": "nav.capture_markers", "capture_fixture": "routing-only",
            ])
            : HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "routing-only capture refusal", extras: [
                    "operation": "nav.capture_markers", "capture_fixture": "routing-only",
                ])
        let channel = MockChannel(
            id: .accessibility,
            failWith: state == "C" ? envelope : nil,
            successEnvelope: state == "A" ? envelope : nil
        )
        let router = ChannelRouter()
        await router.register(channel)
        let result = await NavigateDispatcher.handle(
            command: "capture_markers", params: [:], router: router, cache: StateCache()
        )
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        let calls = await channel.executedOps
        #expect(calls.count == 1)
        #expect(calls.first?.0 == "nav.capture_markers")
        #expect(calls.first?.1 == [:])
        #expect(body["state"] as? String == state)
        #expect(body["operation"] as? String == "nav.capture_markers")
        #expect(body["capture_fixture"] as? String == "routing-only")
        let failed = result.isError ?? false
        if state == "C" {
            #expect(failed)
        } else {
            #expect(!failed)
        }
    }
}

/// With the List Editors shown, the first two cells of every row of the list in the main window answer AXChildren
/// with -25200 on every read (Logic 13.0, 2026-12-23). The capture ended there before it opened the Marker List.
@Suite struct MarkerCaptureWithListEditorsTests {
    @Test(arguments: [true, false])
    func unreadCellsOfTheListEditorsDoNotEndTheCapture(unreadNodeIsACell: Bool) async throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(88_000), window = b.element(88_001), table = b.element(88_002), row = b.element(88_003)
        let cell = b.element(88_004), content = b.element(88_005)
        b.setRole(window, kAXWindowRole as String); b.setRole(table, kAXTableRole as String); b.setRole(row, kAXRowRole as String)
        b.setRole(cell, (unreadNodeIsACell ? kAXCellRole : kAXGroupRole) as String); b.setRole(content, kAXGroupRole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "Song.logicx - 트랙")
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Song.logicx")
        b.setAttribute(content, kAXWindowAttribute as String, window)
        b.setChildren(window, unreadNodeIsACell ? [content, table] : [content, table, cell])
        b.setChildren(table, [row])
        b.setChildren(row, unreadNodeIsACell ? [cell] : [])
        for name in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] { b.setAttribute(app, name as String, window) }
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, content)
        let runtime = b.makeLogicRuntime(appElement: app, childrenResultHandler: { element in
            CFEqual(element, cell) ? .failure(.init(raw: AXError.failure.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let result = await AccessibilityChannel.defaultCaptureMarkers(runtime: runtime) { .error("not opened in this test") }
        let body = try #require(sharedJSONObject(result.message))
        // Only the unread group outside the table is reached by the inventory walk.
        #expect((body["ax_status"] as? String == "-25200") == !unreadNodeIsACell, "\(result.message)")
    }
}
