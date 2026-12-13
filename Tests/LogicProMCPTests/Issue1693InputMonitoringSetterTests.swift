@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1693 — `tracks.set_input_monitoring {track, enabled}`.
///
/// The header shape is the one measured on Logic 13.0 (7801), ko-KR, 2026-12-08: each track's
/// AXLayoutItem carries four AXCheckBoxes described `음소거`, `솔로`, `녹음 활성화`, `입력 모니터링`,
/// all with an empty AXIdentifier. The scenarios marked IM-0n are the PR #1711 review's.
@Suite("#1693 set a track's input monitoring")
struct Issue1693InputMonitoringSetterTests {
    private final class Fixture: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let app: AXUIElement
        let trackList: AXUIElement
        var headers: [AXUIElement] = []
        var monitoring: [AXUIElement?] = []
        var presses: [AXUIElement] = []
        /// Runs once, the first time the target checkbox's value is read.
        var onFirstTargetRead: (() -> Void)?
        /// Runs on every read of the target checkbox's value, with its 1-based count.
        var onTargetRead: ((Int) -> Void)?
        /// A checkbox whose AXDescription read fails with a non-absence AX error.
        var failingDescription: AXUIElement?
        /// Runs on every press, after the pressed checkbox flipped.
        var onPress: ((AXUIElement) -> Void)?
        var target: AXUIElement?
        private var targetReads = 0

        init(_ rows: [(name: String, monitoring: Int?, hasMonitoring: Bool)]) {
            let b = builder
            app = b.element(9000)
            let window = b.element(9001)
            trackList = b.element(9002)
            b.setAttribute(app, kAXMainWindowAttribute as String, window)
            b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            b.setChildren(window, [trackList])
            b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
            b.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
            b.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
            b.setAttribute(app, kAXWindowsAttribute as String, [window])
            for (i, row) in rows.enumerated() {
                let base = 9100 + i * 10
                let header = b.element(base)
                b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
                b.setAttribute(header, kAXTitleAttribute as String, row.name)
                var controls: [(AXUIElement, String, Int?)] = [
                    (b.element(base + 1), "음소거", 0), (b.element(base + 2), "솔로", 0),
                    (b.element(base + 3), "녹음 활성화", 0),
                ]
                let im = row.hasMonitoring ? b.element(base + 4) : nil
                if let im { controls.append((im, "입력 모니터링", row.monitoring)) }
                for (control, desc, value) in controls {
                    b.setAttribute(control, kAXRoleAttribute as String, kAXCheckBoxRole as String)
                    b.setAttribute(control, kAXDescriptionAttribute as String, desc)
                    b.setAttribute(control, kAXIdentifierAttribute as String, "")
                    if let value { b.setAttribute(control, kAXValueAttribute as String, value) }
                }
                b.setChildren(header, controls.map(\.0))
                headerControls.append(controls.map(\.0))
                headers.append(header)
                monitoring.append(im)
            }
            b.setChildren(trackList, headers)
        }

        func value(_ element: AXUIElement?) -> Int? {
            element.flatMap { (builder.attributeValue($0, kAXValueAttribute as String) as? NSNumber)?.intValue }
        }

        /// The builder keeps children outside its attribute table, so the fixture remembers them.
        private(set) var headerControls: [[AXUIElement]] = []

        func children(_ element: AXUIElement) -> [AXUIElement] {
            headers.firstIndex { CFEqual($0, element) }.map { headerControls[$0] } ?? []
        }

        func channel(flips: Bool = true) -> AccessibilityChannel {
            let logic = AXLogicProElements.Runtime(
                logicProPID: { 4242 },
                ax: builder.makeAXRuntime(
                    appElement: app,
                    attributeValueHandler: { element, attribute in
                        if attribute == kAXValueAttribute as String, let t = self.target, CFEqual(element, t) {
                            self.targetReads += 1
                            if self.targetReads == 1 { self.onFirstTargetRead?() }
                            self.onTargetRead?(self.targetReads)
                        }
                        return nil
                    },
                    attributeValueResultHandler: { element, attribute in
                        guard attribute == kAXDescriptionAttribute as String, let bad = self.failingDescription,
                              CFEqual(element, bad) else { return nil }
                        return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                    },
                    setAttributeHandler: nil,
                    performActionHandler: { element, action in
                        guard action == kAXPressAction as String else { return true }
                        self.presses.append(element)
                        if flips, let now = self.value(element) {
                            self.builder.setAttribute(element, kAXValueAttribute as String, now == 0 ? 1 : 0)
                        }
                        self.onPress?(element)
                        return true
                    }
                )
            )
            return AccessibilityChannel(runtime: .axBacked(
                isTrusted: { true }, isLogicProRunning: { true }, logicRuntime: logic,
                processRuntime: ProcessUtils.Runtime(
                    logicProPID: { 4242 }, fallbackLogicProPID: { 4242 }, logicProRunning: { true },
                    activateLogicPro: { true }, logicIsFrontmost: { true }, logicProBundleURL: { nil }
                )
            ))
        }

        func set(_ index: Int, _ enabled: Bool, expecting name: String, flips: Bool = true)
            async -> (ChannelResult, [String: Any]) {
            target = monitoring[index]
            let result = await channel(flips: flips).execute(operation: "track.set_input_monitoring", params: [
                "index": String(index), "enabled": String(enabled), "expected_name": name,
            ])
            let body = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any]) ?? [:]
            return (result, body)
        }
    }

    private static func rows(_ names: [String], on: Set<Int> = []) -> [(name: String, monitoring: Int?, hasMonitoring: Bool)] {
        names.enumerated().map { ($1, on.contains($0) ? 1 : 0, true) }
    }

    @Test("a press lands on the named track and is read back from the same checkbox")
    func pressLands() async throws {
        let f = Fixture(Self.rows(["A", "B"]))
        let box = try #require(f.monitoring[1])
        let (result, o) = await f.set(1, true, expecting: "B")
        #expect(result.isSuccess)
        #expect(o["state"] as? String == "A")
        #expect(o["action"] as? String == "press")
        #expect(o["verification_source"] as? String == "same_checkbox_reread")
        #expect(f.presses.count == 1)
        #expect(f.presses.contains { CFEqual($0, box) })
        #expect(f.value(box) == 1)
    }

    @Test("Both audio tracks stay monitored until their individual requests to switch off")
    func simultaneousMonitoringAndIndependentCleanup() async throws {
        let names = ["Lead", "Room"]
        let f = Fixture(Self.rows(names))
        let first = try #require(f.monitoring[0])
        let second = try #require(f.monitoring[1])
        let requests = [(0, true, [1, 0]), (1, true, [1, 1]), (1, false, [1, 0]), (0, false, [0, 0])]
        for (index, enabled, expected) in requests {
            let (result, receipt) = await f.set(index, enabled, expecting: names[index])
            #expect(result.isSuccess)
            #expect(receipt["state"] as? String == "A")
            let observed = try #require(receipt["observed"] as? Bool)
            if enabled { #expect(observed) } else { #expect(!observed) }
            #expect(receipt["peer_census"] as? String == "complete")
            let changed = try #require(receipt["other_tracks_changed"] as? [[String: Any]])
            #expect(changed.isEmpty)
            let values = try [first, second].map { try #require(f.value($0)) }
            #expect(values == expected)
        }
        #expect(f.presses.elementsEqual([first, second, second, first], by: { CFEqual($0, $1) }))
    }

    @Test("A folder with disclosure, mute and solo leaves the monitored audio peers alone")
    func folderHeaderWithoutMonitoringRefusesWithoutPressing() async throws {
        let f = Fixture([("Lead", 1, true), ("Room", 1, true), ("Folder", nil, false)])
        let disclosure = f.builder.element(9199)
        f.builder.setRole(disclosure, kAXDisclosureTriangleRole as String)
        f.builder.setAttribute(disclosure, kAXValueAttribute as String, 0)
        let folder = f.headers[2]
        let controls = Array(f.children(folder).prefix(2))
        f.builder.setChildren(folder, [disclosure] + controls)
        let (result, receipt) = await f.set(2, true, expecting: "Folder")
        #expect(!result.isSuccess)
        #expect(receipt["state"] as? String == "C")
        #expect(receipt["error"] as? String == "unsupported_track_type")
        #expect(receipt["reason"] as? String == "input_monitoring_not_offered")
        #expect(f.presses.isEmpty)
        #expect(f.value(f.monitoring[0]) == 1)
        #expect(f.value(f.monitoring[1]) == 1)
        #expect(f.value(disclosure) == 0)
        #expect(controls.compactMap { f.value($0) } == [0, 0])
    }

    @Test("IM-01: another track moved into the row before lookup is refused, nothing pressed")
    func shiftedBeforeLookup() async {
        // A's reference resolved at row 0; B now sits there.
        let f = Fixture(Self.rows(["B", "A"]))
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "target_identity_mismatch")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-01: a rail change after the checkbox was captured is refused before the press")
    func shiftedAfterCapture() async {
        let f = Fixture(Self.rows(["A", "B"]))
        f.onFirstTargetRead = {
            f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "B2")
        }
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "target_identity_mismatch")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-01: two tracks that carry the requested name are refused")
    func duplicateNameRefused() async {
        let f = Fixture(Self.rows(["A", "A"]))
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "ambiguous_target_name")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-02: an unreadable value is never pressed blind")
    func unreadableValueNotPressed() async {
        let f = Fixture([("A", nil, true)])
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "track_state_unreadable")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-02: an AXButton with the same description does not decide the reading")
    func buttonDoesNotShadowCheckbox() async throws {
        let f = Fixture(Self.rows(["A"]))
        let box = try #require(f.monitoring[0])
        let decoy = f.builder.element(9199)
        f.builder.setAttribute(decoy, kAXRoleAttribute as String, kAXButtonRole as String)
        f.builder.setAttribute(decoy, kAXDescriptionAttribute as String, "입력 모니터링")
        f.builder.setAttribute(decoy, kAXValueAttribute as String, 1)
        f.builder.setChildren(f.headers[0], [decoy] + f.children(f.headers[0]))
        let (_, o) = await f.set(0, true, expecting: "A")
        #expect(o["action"] as? String == "press")
        #expect(f.presses.count == 1)
        #expect(f.presses.contains { CFEqual($0, box) })
        #expect(f.value(box) == 1)
    }

    @Test("IM-02: two matching checkboxes are ambiguous, not unsupported")
    func ambiguousRefused() async {
        let f = Fixture(Self.rows(["A"]))
        let second = f.builder.element(9198)
        f.builder.setAttribute(second, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        f.builder.setAttribute(second, kAXDescriptionAttribute as String, "입력 모니터링")
        f.builder.setAttribute(second, kAXValueAttribute as String, 0)
        f.builder.setChildren(f.headers[0], f.children(f.headers[0]) + [second])
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["reason"] as? String == "input_monitoring_control_ambiguous")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-02: a fully read header with no checkbox at all is unsupported_track_type")
    func absentIsUnsupported() async {
        let f = Fixture([("A", nil, false)])
        f.builder.setChildren(f.headers[0], [])
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "unsupported_track_type")
        #expect(f.presses.isEmpty)
    }

    @Test("already in the requested state is an observed no-op with no press")
    func alreadyOnIsNoOp() async {
        let f = Fixture(Self.rows(["A"], on: [0]))
        let (_, o) = await f.set(0, true, expecting: "A")
        #expect(o["state"] as? String == "A")
        #expect(o["action"] as? String == "no-op")
        #expect(f.presses.isEmpty)
    }

    @Test("a press Logic ignores never becomes State A")
    func ignoredPressFailsClosed() async {
        let f = Fixture(Self.rows(["A"]))
        let (result, o) = await f.set(0, true, expecting: "A", flips: false)
        #expect(!result.isSuccess)
        #expect(o["state"] as? String != "A")
    }

    @Test("IM-03: a peer Logic switched off is named by identity")
    func peerChangeReported() async throws {
        let f = Fixture(Self.rows(["A", "B"], on: [0]))
        let a = try #require(f.monitoring[0])
        f.onPress = { _ in f.builder.setAttribute(a, kAXValueAttribute as String, 0) }
        let (_, o) = await f.set(1, true, expecting: "B")
        let changed = try #require(o["other_tracks_changed"] as? [[String: Any]])
        #expect(changed.count == 1)
        #expect(changed.first?["name"] as? String == "A")
        #expect(changed.first?["after"] as? String == "off")
        #expect(o["peer_census"] as? String == "complete")
    }

    @Test("IM-03: a peer unreadable before and after is unverified, not unchanged")
    func peerUnreadableBothSides() async throws {
        let f = Fixture([("A", nil, true), ("B", 0, true)])
        let (_, o) = await f.set(1, true, expecting: "B")
        let unverified = try #require(o["unverified_tracks"] as? [[String: Any]])
        #expect(unverified.contains { $0["name"] as? String == "A" && $0["reason"] as? String == "unreadable_before" })
        #expect(o["peer_census"] as? String == "incomplete")
    }

    @Test("IM-03: a peer unreadable only after the press is unverified, not changed")
    func peerUnreadableAfter() async throws {
        let f = Fixture(Self.rows(["A", "B"], on: [0]))
        let a = try #require(f.monitoring[0])
        f.onPress = { _ in f.builder.removeAttribute(a, kAXValueAttribute as String) }
        let (_, o) = await f.set(1, true, expecting: "B")
        let changed = try #require(o["other_tracks_changed"] as? [Any])
        #expect(changed.isEmpty)
        let unverified = try #require(o["unverified_tracks"] as? [[String: Any]])
        #expect(unverified.first?["reason"] as? String == "unreadable_after")
    }

    @Test("IM-03: hidden and reordered peers are reported, and compared by identity")
    func peerHiddenAndReordered() async throws {
        let f = Fixture(Self.rows(["A", "B", "C", "D"], on: [1]))
        let b = try #require(f.monitoring[1])
        f.onPress = { _ in
            // C moves above B and A is hidden; B is switched off.
            f.builder.setChildren(f.trackList, [f.headers[2], f.headers[1], f.headers[3]])
            f.builder.setAttribute(b, kAXValueAttribute as String, 0)
        }
        let (_, o) = await f.set(3, true, expecting: "D")
        let unverified = try #require(o["unverified_tracks"] as? [[String: Any]])
        #expect(unverified.contains { $0["name"] as? String == "A" && $0["reason"] as? String == "hidden_after" })
        let reordered = try #require(o["peers_reordered"] as? Bool)
        #expect(reordered)
        let changed = try #require(o["other_tracks_changed"] as? [[String: Any]])
        #expect(changed.count == 1)
        #expect(changed.first?["name"] as? String == "B")
    }

    @Test("IM-PRESS: a value that changed after the rail scan decides the call, nothing pressed")
    func lateValueChange() async throws {
        let f = Fixture(Self.rows(["A", "B"]))
        let box = try #require(f.monitoring[0])
        // Read 1 is the rail scan; read 2 is the decision read. Logic turns it on in between.
        f.onTargetRead = { n in if n == 2 { f.builder.setAttribute(box, kAXValueAttribute as String, 1) } }
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(result.isSuccess)
        #expect(o["action"] as? String == "no-op")
        #expect(f.presses.isEmpty)
        #expect(f.value(box) == 1)
    }

    @Test("IM-PRESS: a rename after the name was sampled refuses even an already-matching no-op")
    func lateIdentityChangeNoOp() async {
        let f = Fixture(Self.rows(["A", "B"], on: [0]))
        f.onFirstTargetRead = { f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "B2") }
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "target_identity_mismatch")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-AX-READ: a mixed value (2) is neither on nor off, nothing pressed")
    func mixedValueRefused() async throws {
        let f = Fixture(Self.rows(["A"]))
        let box = try #require(f.monitoring[0])
        f.builder.setAttribute(box, kAXValueAttribute as String, 2)
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "track_state_unreadable")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-AX-READ: a checkbox whose description cannot be read is unreadable, not absent")
    func failedDescriptionRead() async throws {
        let f = Fixture(Self.rows(["A"]))
        f.failingDescription = f.children(f.headers[0]).first
        let (result, o) = await f.set(0, true, expecting: "A")
        #expect(!result.isSuccess)
        #expect(o["error"] as? String == "track_state_unreadable")
        #expect(f.presses.isEmpty)
    }

    @Test("IM-AX-READ: a same-label button on a peer does not hide that peer's change")
    func shadowedPeer() async throws {
        let f = Fixture(Self.rows(["A", "B"], on: [0]))
        let a = try #require(f.monitoring[0])
        let decoy = f.builder.element(9197)
        f.builder.setAttribute(decoy, kAXRoleAttribute as String, kAXButtonRole as String)
        f.builder.setAttribute(decoy, kAXDescriptionAttribute as String, "입력 모니터링")
        f.builder.setAttribute(decoy, kAXValueAttribute as String, 1)
        f.builder.setChildren(f.headers[0], [decoy] + f.children(f.headers[0]))
        f.onPress = { _ in f.builder.setAttribute(a, kAXValueAttribute as String, 0) }
        let (_, o) = await f.set(1, true, expecting: "B")
        let changed = try #require(o["other_tracks_changed"] as? [[String: Any]])
        #expect(changed.count == 1)
        #expect(changed.first?["name"] as? String == "A")
    }

    @Test("IM-04: omitting enabled never reaches the channel")
    func enabledIsRequired() async throws {
        let router = ChannelRouter()
        let channel = MockChannel(id: .accessibility)
        await router.register(channel)
        let result = await TrackDispatcher.handle(
            command: "set_input_monitoring",
            params: ["index": .int(0), "expected_name": .string("A")],
            router: router, cache: StateCache()
        )
        let refused = try #require(result.isError)
        #expect(refused)
        #expect(await channel.executedOps.isEmpty)
        let contract = try #require(OperationRegistry.parameterContracts[.tracksSetInputMonitoring])
        #expect(contract.required.contains(["enabled"]))
    }

    @Test("a bare index without expected_name is refused as uncorroborated")
    func bareIndexRefused() async throws {
        let router = ChannelRouter()
        let channel = MockChannel(id: .accessibility)
        await router.register(channel)
        let result = await TrackDispatcher.handle(
            command: "set_input_monitoring",
            params: ["index": .int(0), "enabled": .bool(true)],
            router: router, cache: StateCache()
        )
        let refused = try #require(result.isError)
        #expect(refused)
        #expect(await channel.executedOps.isEmpty)
    }

    @Test("the public command is registered as a corroborated, verified mutation")
    func registered() {
        let spec = OperationRegistry.spec(tool: ToolID.logicTracks.rawValue, command: "set_input_monitoring")
        #expect(spec?.id == .tracksSetInputMonitoring)
        #expect(spec?.indexBinding == .corroborated)
        #expect(ChannelRouter.v2RoutingTable["track.set_input_monitoring"] == [.accessibility])
    }
}
