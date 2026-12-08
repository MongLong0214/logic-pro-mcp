@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1693 — `tracks.set_input_monitoring {track, enabled}`.
///
/// The header shape is the one measured on Logic 13.0 (7801), ko-KR, 2026-12-08: each track's
/// AXLayoutItem carries four AXCheckBoxes described `음소거`, `솔로`, `녹음 활성화`, `입력 모니터링`,
/// all with an empty AXIdentifier. Audio, software instrument, Session Player and external MIDI
/// headers all carried the Input Monitoring checkbox.
@Suite("#1693 set a track's input monitoring")
struct Issue1693InputMonitoringSetterTests {
    private struct Fixture {
        let builder: FakeAXRuntimeBuilder
        let app: AXUIElement
        let monitoring: [AXUIElement?]
    }

    private func makeFixture(withMonitoring: [Bool], monitoringValue: Int = 0) -> Fixture {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(9000)
        let window = b.element(9001)
        let trackList = b.element(9002)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setChildren(window, [trackList])
        b.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
        b.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
        b.setAttribute(app, kAXWindowsAttribute as String, [AXUIElement]())
        var headers: [AXUIElement] = []
        var monitoring: [AXUIElement?] = []
        for (i, has) in withMonitoring.enumerated() {
            let base = 9100 + i * 10
            let header = b.element(base)
            b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setAttribute(header, kAXTitleAttribute as String, "Track \(i + 1)")
            b.setAttribute(header, kAXSelectedAttribute as String, i == 0)
            var controls: [(AXUIElement, String)] = [
                (b.element(base + 1), "음소거"), (b.element(base + 2), "솔로"), (b.element(base + 3), "녹음 활성화"),
            ]
            let im = has ? b.element(base + 4) : nil
            if let im { controls.append((im, "입력 모니터링")) }
            for (control, desc) in controls {
                b.setAttribute(control, kAXRoleAttribute as String, kAXCheckBoxRole as String)
                b.setAttribute(control, kAXDescriptionAttribute as String, desc)
                b.setAttribute(control, kAXIdentifierAttribute as String, "")
                b.setAttribute(control, kAXValueAttribute as String, control == im ? monitoringValue : 0)
            }
            b.setChildren(header, controls.map(\.0))
            headers.append(header)
            monitoring.append(im)
        }
        b.setChildren(trackList, headers)
        return Fixture(builder: b, app: app, monitoring: monitoring)
    }

    private final class Recorder: @unchecked Sendable {
        var keys = 0
        var mouse = 0
        var presses: [AXUIElement] = []
        func runtime() -> AXMouseHelper.Runtime {
            AXMouseHelper.Runtime(
                postMouseEvent: { _, _, _ in self.mouse += 1; return true },
                postKeyEvent: { _ in self.keys += 1; return true },
                postUnicodeScalar: { _ in false },
                sleepMicros: { _ in },
                postFlaggedKeyEvent: { _, _ in self.keys += 1; return true }
            )
        }
    }

    private func channel(_ f: Fixture, _ r: Recorder, flips: Bool, clears: AXUIElement? = nil) -> AccessibilityChannel {
        let logic = AXLogicProElements.Runtime(
            logicProPID: { 4242 },
            ax: f.builder.makeAXRuntime(appElement: f.app, setAttributeHandler: nil, performActionHandler: { element, action in
                guard action == kAXPressAction as String else { return true }
                r.presses.append(element)
                if flips, f.monitoring.contains(where: { $0 == element }) {
                    let now = (f.builder.attributeValue(element, kAXValueAttribute as String) as? NSNumber)?.intValue ?? 0
                    f.builder.setAttribute(element, kAXValueAttribute as String, now == 0 ? 1 : 0)
                    if let clears { f.builder.setAttribute(clears, kAXValueAttribute as String, 0) }
                }
                return true
            })
        )
        return AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, logicRuntime: logic,
            trackToggleKeyRuntime: r.runtime(),
            processRuntime: ProcessUtils.Runtime(
                logicProPID: { 4242 }, fallbackLogicProPID: { 4242 }, logicProRunning: { true },
                activateLogicPro: { true }, logicIsFrontmost: { true }, logicProBundleURL: { nil }
            )
        ))
    }

    private func object(_ raw: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
    }

    @Test("a press on the header checkbox lands and is read back from a fresh header lookup")
    func pressLandsWithIndependentReadback() async throws {
        let f = makeFixture(withMonitoring: [true, true])
        let r = Recorder()
        let result = await channel(f, r, flips: true)
            .execute(operation: "track.set_input_monitoring", params: ["index": "1", "enabled": "true"])
        let o = object(result.message)
        #expect(result.isSuccess)
        #expect(o["state"] as? String == "A")
        #expect(o["button"] as? String == "Input Monitoring")
        #expect(try #require(o["observed"] as? Bool))
        #expect(o["verification_source"] as? String == "ax_value+header_reread")
        #expect(r.presses.count == 1 && r.presses.first == f.monitoring[1])
        #expect(r.keys == 0 && r.mouse == 0)
    }

    @Test("another track that Logic switched off is named in the reply")
    func otherTrackChangeIsReported() async throws {
        let f = makeFixture(withMonitoring: [true, true])
        let first = try #require(f.monitoring[0])
        f.builder.setAttribute(first, kAXValueAttribute as String, 1)
        let r = Recorder()
        let result = await channel(f, r, flips: true, clears: first)
            .execute(operation: "track.set_input_monitoring", params: ["index": "1", "enabled": "true"])
        let o = object(result.message)
        #expect(o["state"] as? String == "A")
        let changed = try #require(o["other_tracks_changed"] as? [[String: Any]])
        #expect(changed.count == 1)
        #expect(changed.first?["track"] as? Int == 0)
        #expect(changed.first?["before"] as? String == "on")
        #expect(changed.first?["after"] as? String == "off")
    }

    @Test("already in the requested state is an observed no-op with no press")
    func alreadyOnIsNoOp() async {
        let f = makeFixture(withMonitoring: [true], monitoringValue: 1)
        let r = Recorder()
        let result = await channel(f, r, flips: true)
            .execute(operation: "track.set_input_monitoring", params: ["index": "0", "enabled": "true"])
        let o = object(result.message)
        #expect(o["state"] as? String == "A")
        #expect(o["action"] as? String == "no-op")
        #expect(r.presses.isEmpty)
    }

    @Test("a header without the checkbox is refused with a named reason")
    func headerWithoutCheckboxIsRefused() async {
        let f = makeFixture(withMonitoring: [false])
        let r = Recorder()
        let result = await channel(f, r, flips: true)
            .execute(operation: "track.set_input_monitoring", params: ["index": "0", "enabled": "true"])
        let o = object(result.message)
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "unsupported_track_type")
        #expect(o["reason"] as? String == "input_monitoring_not_offered")
        #expect(r.presses.isEmpty)
    }

    @Test("a press Logic ignores never becomes State A and posts no key")
    func ignoredPressFailsClosed() async {
        let f = makeFixture(withMonitoring: [true])
        let r = Recorder()
        let result = await channel(f, r, flips: false)
            .execute(operation: "track.set_input_monitoring", params: ["index": "0", "enabled": "true"])
        #expect(!result.isSuccess)
        #expect(object(result.message)["state"] as? String != "A")
        #expect(r.keys == 0 && r.mouse == 0)
    }

    @Test("the public command is registered as a verified, stable-target mutation")
    func registered() {
        let spec = OperationRegistry.spec(tool: ToolID.logicTracks.rawValue, command: "set_input_monitoring")
        #expect(spec?.id == .tracksSetInputMonitoring)
        #expect(ChannelRouter.v2RoutingTable["track.set_input_monitoring"] == [.accessibility])
    }
}
