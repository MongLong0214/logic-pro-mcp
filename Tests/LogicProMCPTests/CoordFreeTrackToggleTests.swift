@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #106 / ADR-001 — the track mute/solo/arm actuator ladder is COORDINATE-FREE.
/// Each op actuates via AX/keyboard only (no mouse click), determines success by
/// RE-READING the checkbox AXValue (never the AX action's return code), and fails
/// closed (never a coordinate fallback) when the read-back never reaches the
/// desired state. Every test is deterministic (fakes, no live Logic) and each
/// asserts ZERO mouse events — the coordinate rung is gone.
@Suite("#106 coordinate-free track toggle actuator")
struct CoordFreeTrackToggleTests {

    // MARK: - Fixtures / doubles

    /// Records the CGEvent keyboard + mouse posts a coordinate-free actuator
    /// makes, and (optionally) mutates the fake AX tree when a key lands — the
    /// deterministic stand-in for "Logic honoured the key command".
    private final class KeyMouseRecorder: @unchecked Sendable {
        var keyEvents: [CGKeyCode] = []
        var flaggedKeyEvents: [(code: CGKeyCode, flags: CGEventFlags)] = []
        var mouseEvents: [(type: CGEventType, point: CGPoint, clickCount: Int64)] = []
        var onKeyEvent: ((CGKeyCode) -> Void)?
        var onFlaggedKey: ((CGKeyCode, CGEventFlags) -> Void)?
        // When false, `postFlaggedKeyEvent` reports a FAILED post (still records the
        // attempt and runs onFlaggedKey) — models a chord post that Logic rejected.
        var flaggedKeyPostSucceeds = true
        var armKeyAssignment: @Sendable () -> ArmKeyAssignment = {
            .chord(AccessibilityChannel.defaultArmKeyCode, AccessibilityChannel.defaultArmModifiers)
        }

        func runtime() -> AXMouseHelper.Runtime {
            AXMouseHelper.Runtime(
                postMouseEvent: { type, point, clickCount in
                    self.mouseEvents.append((type, point, clickCount))
                    return true
                },
                postKeyEvent: { code in
                    self.keyEvents.append(code)
                    self.onKeyEvent?(code)
                    return true
                },
                postUnicodeScalar: { _ in false },
                sleepMicros: { _ in },
                postFlaggedKeyEvent: { code, flags in
                    self.flaggedKeyEvents.append((code, flags))
                    self.onFlaggedKey?(code, flags)
                    return self.flaggedKeyPostSucceeds
                },
                armKeyAssignment: { self.armKeyAssignment() }
            )
        }
    }

    private final class FrontmostProbe: @unchecked Sendable {
        var falseReadsRemaining: Int
        var checks = 0

        init(falseReads: Int) {
            falseReadsRemaining = falseReads
        }

        func read() -> Bool {
            checks += 1
            if falseReadsRemaining > 0 {
                falseReadsRemaining -= 1
                return false
            }
            return true
        }
    }

    private final class ActivationProbe: @unchecked Sendable {
        var calls = 0

        func activate() -> Bool {
            calls += 1
            return true
        }
    }

    private struct ToggleFixture {
        let builder: FakeAXRuntimeBuilder
        let app: AXUIElement
        let headers: [AXUIElement]
        let mute: [AXUIElement]
        let solo: [AXUIElement]
        let arm: [AXUIElement]
        let recordCheckbox: AXUIElement // control-bar transport Record (arm honesty guard)
    }

    /// A Logic-12-shaped fake: an AXList("Track Headers") of AXLayoutItem rows,
    /// each carrying Mute/Solo/Record-Enable AXCheckBoxes (value 0) plus an
    /// AXSelected flag. `selected` seeds which rows report AXSelected == true.
    private func makeToggleFixture(
        trackCount: Int = 1,
        selected: Set<Int> = [0],
        nilSelected: Set<Int> = []
    ) -> ToggleFixture {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(9000)
        let window = b.element(9001)
        let trackList = b.element(9002)
        let controlBar = b.element(9003)
        let recordCheckbox = b.element(9004)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setChildren(window, [trackList, controlBar])
        b.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
        b.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
        b.setRole(window, kAXWindowRole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "Toggle - Tracks")
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        // Control bar with the transport Record checkbox (value 0 = not
        // recording) so `transportRecordingState` can read it in arm tests.
        b.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
        b.setChildren(controlBar, [recordCheckbox])
        b.setAttribute(recordCheckbox, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(recordCheckbox, kAXTitleAttribute as String, "Record")
        b.setAttribute(recordCheckbox, kAXValueAttribute as String, 0)

        var headers: [AXUIElement] = []
        var mutes: [AXUIElement] = []
        var solos: [AXUIElement] = []
        var arms: [AXUIElement] = []
        for i in 0..<trackCount {
            let base = 9100 + i * 10
            let header = b.element(base)
            let mute = b.element(base + 1)
            let solo = b.element(base + 2)
            let arm = b.element(base + 3)
            b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setAttribute(header, kAXTitleAttribute as String, "Track \(i + 1)")
            // `nilSelected` leaves AXSelected UNSET (nil/unreadable) for those rows,
            // modelling headers that omit the attribute (#5 fail-closed input).
            if !nilSelected.contains(i) {
                b.setAttribute(header, kAXSelectedAttribute as String, selected.contains(i))
            }
            for (control, desc) in [(mute, "Mute"), (solo, "Solo"), (arm, "Record Enable")] {
                b.setAttribute(control, kAXRoleAttribute as String, kAXCheckBoxRole as String)
                b.setAttribute(control, kAXDescriptionAttribute as String, desc)
                b.setAttribute(control, kAXValueAttribute as String, 0)
            }
            let name = b.element(base + 4)
            b.setRole(name, kAXTextFieldRole as String)
            b.setAttribute(name, kAXDescriptionAttribute as String, "Track \(i + 1)")
            b.setChildren(name, [])
            b.setChildren(header, [mute, solo, arm, name])
            headers.append(header); mutes.append(mute); solos.append(solo); arms.append(arm)
        }
        b.setChildren(trackList, headers)
        b.installTrackMixer(window: window, rail: trackList)
        return ToggleFixture(
            builder: b, app: app, headers: headers,
            mute: mutes, solo: solos, arm: arms, recordCheckbox: recordCheckbox
        )
    }

    /// A process runtime whose `activateLogicPro` is a no-op — keeps the
    /// coordinate-free path from reaching for the real Logic app under test.
    private func noopProcessRuntime(
        activateLogicPro: @escaping @Sendable () -> Bool = { true },
        logicIsFrontmost: @escaping @Sendable () -> Bool = { true }
    ) -> ProcessUtils.Runtime {
        ProcessUtils.Runtime(
            logicProPID: { 4242 },
            fallbackLogicProPID: { 4242 },
            logicProRunning: { true },
            activateLogicPro: activateLogicPro,
            logicIsFrontmost: logicIsFrontmost,
            logicProBundleURL: { nil }
        )
    }

    private func makeChannel(
        _ fixture: ToggleFixture,
        keyRuntime: AXMouseHelper.Runtime,
        performAction: (@Sendable (AXUIElement, String) -> Bool)? = nil,
        setAttribute: (@Sendable (AXUIElement, String, Any) -> Bool)? = nil,
        logicProPID: @escaping @Sendable () -> pid_t? = { 4242 },
        activateLogicPro: @escaping @Sendable () -> Bool = { true },
        logicIsFrontmost: @escaping @Sendable () -> Bool = { true },
        attributeValueHandler: (@Sendable (AXUIElement, String) -> AnyObject??)? = nil,
        attributeValueResultHandler: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXHelpers.AXStatusError>?)? = nil
    ) -> AccessibilityChannel {
        let logic = AXLogicProElements.Runtime(
            logicProPID: logicProPID,
            ax: fixture.builder.makeAXRuntime(
                appElement: fixture.app,
                attributeValueHandler: attributeValueHandler,
                attributeValueResultHandler: attributeValueResultHandler,
                setAttributeHandler: setAttribute,
                performActionHandler: performAction
            )
        )
        return AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true },
            isLogicProRunning: { true },
            logicRuntime: logic,
            trackToggleKeyRuntime: keyRuntime,
            processRuntime: noopProcessRuntime(
                activateLogicPro: activateLogicPro,
                logicIsFrontmost: logicIsFrontmost
            )
        ))
    }

    private func object(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func boolValue(_ fixture: ToggleFixture, _ element: AXUIElement) -> Bool? {
        (fixture.builder.attributeValue(element, kAXValueAttribute as String) as? NSNumber)?.boolValue
    }

    // MARK: - Solo

    @Test("solo flips on AXPress → verified State A via press, ZERO mouse/key")
    func soloAXPressFlipsVerifiedStateA() async throws {
        let f = makeToggleFixture()
        let solo = f.solo[0]
        let key = KeyMouseRecorder()
        // Real Logic: AXPress on the Solo checkbox flips it directly.
        let channel = makeChannel(f, keyRuntime: key.runtime()) { element, action in
            if element == solo, action == kAXPressAction as String {
                f.builder.setAttribute(solo, kAXValueAttribute as String, 1)
            }
            return true
        }

        let result = await channel.execute(operation: "track.set_solo", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        let v1 = try #require(obj?["verified"] as? Bool)
        #expect(v1)
        #expect(obj?["action"] as? String == "press")
        #expect(obj?["button"] as? String == "Solo")
        let v2 = try #require(boolValue(f, solo))
        #expect(v2)
        #expect(key.keyEvents.isEmpty)
        #expect(key.mouseEvents.isEmpty)
    }

    @Test("success is judged by the read-back, not the AX return code (#106 sites-6/7)")
    func soloReadbackBeatsReturnCode() async throws {
        let f = makeToggleFixture()
        let solo = f.solo[0]
        let key = KeyMouseRecorder()
        // The action REPORTS failure (false) yet the control actually moved —
        // exactly the live #106 sites-6/7 signature. Only a read-back-driven
        // ladder reaches State A here; a return-code-gated one would State C.
        let channel = makeChannel(f, keyRuntime: key.runtime()) { element, action in
            if element == solo, action == kAXPressAction as String {
                f.builder.setAttribute(solo, kAXValueAttribute as String, 1)
                return false
            }
            return true
        }

        let result = await channel.execute(operation: "track.set_solo", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        #expect(obj?["action"] as? String == "press")
        let v1 = try #require(boolValue(f, solo))
        #expect(v1)
    }

    @Test("solo: AXPress no-ops, exclusive-select + key 's' flips → State A keyboard-solo")
    func soloKeyboardActuatorFlipsStateA() async throws {
        let f = makeToggleFixture()
        let solo = f.solo[0]
        let key = KeyMouseRecorder()
        key.onKeyEvent = { code in
            if code == AccessibilityChannel.trackSoloKeyCode {
                f.builder.setAttribute(solo, kAXValueAttribute as String, 1)
            }
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(
            operation: "track.set_solo", params: ["index": "0", "enabled": "true"]
        )

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect((obj?["state"] as? String)! == "A")
        #expect(obj?["action"] as? String == "keyboard-solo")
        #expect(boolValue(f, solo)!)
        #expect(key.keyEvents == [AccessibilityChannel.trackSoloKeyCode])
        #expect(key.mouseEvents.isEmpty)
    }

    @Test("solo keyboard rung refuses unsafe focus and posts no key")
    func soloRefusesWhenFocusIsEditableText() async throws {
        let f = makeToggleFixture()
        let textField = f.builder.element(9500)
        f.builder.setAttribute(textField, kAXRoleAttribute as String, kAXTextFieldRole as String)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, textField)
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(
            operation: "track.set_solo", params: ["index": "0", "enabled": "true"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect((obj?["state"] as? String)! == "C")
        #expect((obj?["error"] as? String)! == "unsafe_focus_for_synthetic_key")
        #expect(key.keyEvents.isEmpty)
        #expect(!boolValue(f, f.solo[0])!)
    }

    @Test("solo keyboard rung refuses non-exclusive selection and posts no key")
    func soloRefusesWhenSelectionIsNotExclusive() async throws {
        let f = makeToggleFixture(trackCount: 2, selected: [0, 1])
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(
            operation: "track.set_solo", params: ["index": "0", "enabled": "true"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect((obj?["state"] as? String)! == "C")
        #expect((obj?["error"] as? String)! == "selection_not_exclusive")
        #expect(key.keyEvents.isEmpty)
        #expect(!boolValue(f, f.solo[0])!)
    }

    private func selectingChannel(
        _ fixture: ToggleFixture, keys: KeyMouseRecorder, ignoreRestore: Bool = false,
        loseForeground: Bool = false, replaceOnRestore: Bool = false,
        input: AXMouseHelper.Runtime? = nil,
        onRestore: (@Sendable () -> Void)? = nil,
        onRead: (@Sendable (AXUIElement, String) -> Void)? = nil
    ) -> AccessibilityChannel {
        let builder = fixture.builder, headers = fixture.headers
        return makeChannel(fixture, keyRuntime: input ?? keys.runtime(), setAttribute: { element, attribute, value in
            if attribute == kAXSelectedChildrenAttribute as String, let rows = value as? [AXUIElement] {
                if !keys.keyEvents.isEmpty { onRestore?() }
                if ignoreRestore && (!keys.keyEvents.isEmpty || !keys.flaggedKeyEvents.isEmpty) { return true }
                for header in headers {
                    builder.setAttribute(header, kAXSelectedAttribute as String, rows.contains { CFEqual(header, $0) })
                }
                if replaceOnRestore && !keys.keyEvents.isEmpty {
                    let other = builder.element(9600)
                    builder.setAttribute(other, kAXRoleAttribute as String, kAXLayoutItemRole as String)
                    builder.setAttribute(other, kAXSelectedAttribute as String, true)
                    builder.setChildren(element, [headers[0], headers[1], other])
                }
                return true
            }
            builder.setAttribute(element, attribute, value)
            return true
        }, logicIsFrontmost: { !loseForeground || keys.keyEvents.isEmpty },
        attributeValueHandler: { element, attribute in
            onRead?(element, attribute)
            return nil
        })
    }

    private func selectedRows(_ fixture: ToggleFixture) -> [Int] {
        fixture.headers.indices.filter {
            fixture.builder.attributeValue(fixture.headers[$0], kAXSelectedAttribute as String) as? Bool == true
        }
    }

    @Test(arguments: ["mute", "solo", "arm"], [true, false])
    func keyboardToggleRestoresSelection(_ command: String, lands: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let keys = KeyMouseRecorder()
        let target = command == "mute" ? f.mute[0] : command == "solo" ? f.solo[0] : f.arm[0]
        let post = {
            #expect(selectedRows(f) == [0])
            if lands { f.builder.setAttribute(target, kAXValueAttribute as String, 1) }
        }
        keys.onKeyEvent = { _ in post() }
        keys.onFlaggedKey = { _, _ in post() }
        let channel = selectingChannel(f, keys: keys)
        let result = await channel.execute(operation: "track.set_\(command)", params: ["index": "0", "enabled": "true"])
        #expect(!keys.keyEvents.isEmpty || !keys.flaggedKeyEvents.isEmpty)
        #expect(selectedRows(f) == [2])
        let value = try #require(boolValue(f, target))
        if lands {
            #expect(value)
            #expect(object(result.message)?["state"] as? String == "A")
        } else {
            #expect(!value)
            #expect(!result.isSuccess)
        }
    }

    /// The write guard, not the read-back, must refuse: in both variants the target reads as the
    /// only selected row afterwards, so only the guard's refusal keeps the key from being posted.
    /// `beforeRetry == false`: the user selects the target themselves before our first write, so
    /// the selection no longer matches the snapshot. `beforeRetry == true`: Logic replaces the
    /// rail (same rows) after our first write, before the re-confirm's write.
    @Test(arguments: ["mute", "solo", "arm"], [false, true])
    func refusedSelectionWriteGuardPostsNoKey(_ command: String, beforeRetry: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let keys = KeyMouseRecorder()
        let target = command == "mute" ? f.mute[0] : command == "solo" ? f.solo[0] : f.arm[0]
        keys.onKeyEvent = { _ in f.builder.setAttribute(target, kAXValueAttribute as String, 1) }
        keys.onFlaggedKey = { _, _ in f.builder.setAttribute(target, kAXValueAttribute as String, 1) }
        let builder = f.builder, headers = f.headers
        let window = builder.element(9001), controlBar = builder.element(9003)
        final class Counter: @unchecked Sendable { var reads = 0; var writes = 0 }
        let counter = Counter()
        @Sendable func select(_ rows: [AXUIElement]) {
            for header in headers {
                builder.setAttribute(header, kAXSelectedAttribute as String, rows.contains { CFEqual(header, $0) })
            }
        }
        let channel = makeChannel(f, keyRuntime: keys.runtime(), setAttribute: { element, attribute, value in
            if attribute == kAXSelectedChildrenAttribute as String, let rows = value as? [AXUIElement] {
                counter.writes += 1
                select(rows)
                if beforeRetry && counter.writes == 1 {
                    let rail = builder.element(9700)
                    builder.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
                    builder.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
                    builder.setChildren(rail, headers)
                    builder.setChildren(window, [rail, controlBar])
                }
                return true
            }
            builder.setAttribute(element, attribute, value)
            return true
        }, attributeValueHandler: { element, attribute in
            // Read 1 of the target's AXSelected is the snapshot; read 2 is the first write guard.
            if !beforeRetry, attribute == kAXSelectedAttribute as String, CFEqual(element, headers[0]) {
                counter.reads += 1
                if counter.reads == 2 { select([headers[0]]) }
            }
            return nil
        })

        let result = await channel.execute(operation: "track.set_\(command)",
                                           params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "selection_not_exclusive")
        #expect(keys.keyEvents.isEmpty)
        #expect(keys.flaggedKeyEvents.isEmpty)
        let value = try #require(boolValue(f, target))
        #expect(!value)
        #expect(selectedRows(f) == [0])
        #expect(counter.writes == (beforeRetry ? 1 : 0))
    }

    @Test(arguments: [true, false])
    func incompleteToggleSnapshotRefusesBeforeSelection(unreadableRole: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [1, 2], nilSelected: unreadableRole ? [] : [2])
        if unreadableRole { f.builder.setAttribute(f.headers[2], kAXRoleAttribute as String, 1) }
        let original = selectedRows(f)
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = selectingChannel(f, keys: keys)
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.isEmpty)
        #expect(selectedRows(f) == original)
        #expect(object(result.message)?["selection_error"] as? String == "selection_snapshot_unreadable")
        #expect(!result.isSuccess && !result.isNotSent)
    }

    @Test(arguments: [true, false])
    func lostSelectionPreservesToggleError(arm: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let keys = KeyMouseRecorder()
        keys.onFlaggedKey = { _, _ in
            f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1)
            f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, "unreadable")
        }
        let channel = selectingChannel(f, keys: keys, ignoreRestore: true)
        let result = await channel.execute(operation: arm ? "track.set_arm" : "track.set_mute",
                                           params: ["index": "0", "enabled": "true"])
        let body = try #require(object(result.message))
        #expect(selectedRows(f) == [0])
        #expect(body["error"] as? String == (arm ? "transport_state_unknown" : "ax_write_failed"))
        let restored = try #require(body["selection_restored"] as? Bool)
        #expect(!restored)
        let attempted = try #require(body["write_attempted"] as? Bool)
        #expect(attempted)
        #expect(!result.isSuccess && !result.isNotSent)
    }

    @Test(arguments: [true, false], [true, false])
    func armOnlyReportsLostSelection(disarming: Bool, unknownTransport: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        if disarming { f.builder.setAttribute(f.arm[1], kAXValueAttribute as String, 1) }
        let keys = KeyMouseRecorder()
        keys.onFlaggedKey = { _, _ in
            if unknownTransport {
                f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, "unreadable")
            }
            for index in selectedRows(f) {
                f.builder.setAttribute(f.arm[index], kAXValueAttribute as String, index == 0 ? 1 : 0)
            }
        }
        let router = ChannelRouter()
        await router.register(selectingChannel(f, keys: keys, ignoreRestore: true))
        let result = await TrackDispatcher.handle(
            command: "arm_only", params: ["index": .int(0)], router: router, cache: StateCache(),
            liveTrackArms: { (0..<3).map { .init(name: "Track \($0 + 1)", isArmed: disarming && $0 == 1) } })
        let body = try #require(object(sharedToolText(result)))
        #expect(keys.flaggedKeyEvents.count == 1)
        #expect(selectedRows(f) == [disarming ? 1 : 0])
        #expect(body["state"] as? String == (unknownTransport || disarming ? "C" : "B"))
        let attempted = try #require(body["target_attempted"] as? Bool)
        #expect(attempted == !disarming)
        let channel = try #require(body["channel_result"] as? [String: Any])
        #expect(channel["state"] as? String == (unknownTransport ? "C" : "B"))
        if unknownTransport { #expect(body["error"] as? String == "transport_state_unknown") }
        let restored = try #require(body["selection_restored"] as? Bool)
        #expect(!restored)
        let unsafe = try #require(body["fallback_unsafe"] as? Bool)
        #expect(unsafe)
        #expect(body["target_track"] as? Int == 0)
    }

    @Test(arguments: [true, false])
    func changedUserContextPreventsRestoreBeforeKey(sourceUnreadable: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        let editor = f.builder.element(9601)
        f.builder.setAttribute(editor, kAXRoleAttribute as String, kAXTextFieldRole as String)
        tis.onSettle = {
            tis.readFails = sourceUnreadable
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
        }
        let keys = KeyMouseRecorder()
        let router = ChannelRouter()
        let fallback = ToggleFallback()
        // #1906: set_mute tries MCU first; it declines (non-terminal) so AX is reached, and the
        // rung AFTER AX (cgEvent) is the one that must never replay the toggle.
        await router.register(MockChannel(id: .mcu, notSent: "declined"))
        await router.register(selectingChannel(f, keys: keys, input: keyRuntime(keys, tis: tis)))
        await router.register(fallback)
        let result = await router.route(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.isEmpty)
        #expect(selectedRows(f) == [0])
        let restored = try #require(object(result.message)?["selection_restored"] as? Bool)
        #expect(!restored)
        #expect(!result.isSuccess && !result.isNotSent)
        #expect(await fallback.calls == 0)
        let attempted = try #require(object(result.message)?["write_attempted"] as? Bool)
        #expect(attempted)
    }

    private actor ToggleFallback: Channel {
        nonisolated let id: ChannelID = .cgEvent
        private(set) var calls = 0
        func start() async throws {}
        func stop() async {}
        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            calls += 1
            return .success("unexpected replay")
        }
        func healthCheck() async -> ChannelHealth { .healthy(detail: "available") }
    }

    @Test(arguments: [true, false], [true, false])
    func selectionPermissionFollowsParentLookup(restoring: Bool, editing: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let keys = KeyMouseRecorder()
        let editor = f.builder.element(9602)
        f.builder.setAttribute(editor, kAXRoleAttribute as String, kAXTextFieldRole as String)
        keys.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = selectingChannel(f, keys: keys, onRead: { element, attribute in
            guard attribute == kAXParentAttribute as String,
                  restoring == !keys.keyEvents.isEmpty,
                  CFEqual(element, f.headers[restoring ? 2 : 0]) else { return }
            if editing {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
            } else {
                for index in f.headers.indices {
                    f.builder.setAttribute(f.headers[index], kAXSelectedAttribute as String, index == 1)
                }
            }
        })
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.count == (restoring ? 1 : 0))
        #expect(selectedRows(f) == [editing ? (restoring ? 0 : 2) : 1])
        #expect(object(result.message)?["state"] as? String == (restoring ? "B" : "C"))
    }

    @Test func unreadablePeerDuringLayoutSettlementVetoesKey() async throws {
        let f = makeToggleFixture(trackCount: 2, selected: [0])
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        tis.onSettle = {
            f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            f.builder.setAttribute(f.headers[1], kAXRoleAttribute as String, "unknown")
        }
        let channel = selectingChannel(f, keys: keys, input: keyRuntime(keys, tis: tis))
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.isEmpty)
        #expect(selectedRows(f) == [0, 1])
        #expect(object(result.message)?["state"] as? String == "C")
    }

    @Test func restorationCannotInvalidateVerifiedValue() async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = selectingChannel(f, keys: keys, onRestore: {
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 0)
        })
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(selectedRows(f) == [2])
        let body = try #require(object(result.message))
        #expect(body["state"] as? String == "B")
        let observed = try #require(body["observed"] as? Bool)
        #expect(!observed)
    }

    @Test func ignoredBulkRestoreRecoversAllRows() async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [1, 2])
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = selectingChannel(f, keys: keys, ignoreRestore: true)
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(selectedRows(f) == [1, 2])
        #expect(object(result.message)?["state"] as? String == "A")
    }

    @Test func unsettledMixerBlocksHeaderOnlyRestoration() async throws {
        let names = ["One", "Two", "Three"]
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        let mixer = try #require(f.mixer)
        let mute = f.b.element(9603)
        f.b.setAttribute(mute, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        f.b.setAttribute(mute, kAXDescriptionAttribute as String, "Mute")
        f.b.setAttribute(mute, kAXValueAttribute as String, 0)
        f.b.setChildren(f.rows[0], [mute] + f.runtime.ax.children(f.rows[0]))
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in f.b.setAttribute(mute, kAXValueAttribute as String, 1) }
        f.onAttributeRead = { [weak f] element, attribute in
            guard let f, f.events.contains("mixer_write:2"), CFEqual(element, mixer),
                  attribute == kAXSelectedChildrenAttribute as String else { return }
            f.b.setAttribute(mixer, attribute, [f.strips[0]])
        }
        let channel = AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, logicRuntime: f.runtime,
            trackToggleKeyRuntime: keys.runtime(), processRuntime: f.processRuntime
        ))
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.count == 1)
        #expect(f.events.contains("mixer_write:2"))
        #expect(object(result.message)?["state"] as? String == "B")
        let restored = try #require(object(result.message)?["selection_restored"] as? Bool)
        #expect(!restored)
    }

    @Test(arguments: ["selection", "focus", "foreground"])
    func changedUserContextPreventsRestore(_ change: String) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            if change == "selection" {
                f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            } else if change == "focus" {
                let editor = f.builder.element(9601)
                f.builder.setAttribute(editor, kAXRoleAttribute as String, kAXTextFieldRole as String)
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
            }
        }
        let channel = selectingChannel(f, keys: keys, loseForeground: change == "foreground")
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.count == 1)
        #expect(selectedRows(f) == [change == "selection" ? 1 : 0])
        let restored = try #require(object(result.message)?["selection_restored"] as? Bool)
        #expect(!restored)
    }

    @Test(arguments: [true, false])
    func replacementDuringRestoreIsNotVerified(multiple: Bool) async throws {
        let f = makeToggleFixture(trackCount: 3, selected: multiple ? [1, 2] : [2])
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = selectingChannel(f, keys: keys, replaceOnRestore: true)
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.count == 1)
        #expect(object(result.message)?["state"] as? String == "B")
        let restored = try #require(object(result.message)?["selection_restored"] as? Bool)
        #expect(!restored)
    }

    @Test func ignoredSelectionRestoreCannotVerifyToggle() async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        let keys = KeyMouseRecorder()
        keys.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = selectingChannel(f, keys: keys, ignoreRestore: true)
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
        #expect(keys.keyEvents.count == 1)
        #expect(selectedRows(f) == [0])
        #expect(object(result.message)?["state"] as? String == "B")
    }

    @Test func armOnlyRestoresSelectionAcrossDisarmAndArm() async throws {
        let f = makeToggleFixture(trackCount: 3, selected: [2])
        f.builder.setAttribute(f.arm[1], kAXValueAttribute as String, 1)
        let keys = KeyMouseRecorder()
        var targets: [[Int]] = []
        keys.onFlaggedKey = { _, _ in
            let selected = selectedRows(f)
            targets.append(selected)
            for index in selected {
                f.builder.setAttribute(f.arm[index], kAXValueAttribute as String, index == 0 ? 1 : 0)
            }
        }
        let router = ChannelRouter()
        await router.register(selectingChannel(f, keys: keys))
        let result = await TrackDispatcher.handle(
            command: "arm_only", params: ["index": .int(0)], router: router, cache: StateCache(),
            liveTrackArms: { (0..<3).map { .init(name: "Track \($0 + 1)", isArmed: $0 == 1) } })
        #expect(object(sharedToolText(result))?["state"] as? String == "A")
        #expect(targets == [[1], [0]])
        #expect(selectedRows(f) == [2])
    }

    // MARK: - Mute: select + key 'm'

    @Test("mute: AXPress no-ops, exclusive-select + key 'm' flips → State A keyboard-mute, ZERO mouse")
    func muteKeyboardActuatorFlipsStateA() async throws {
        let f = makeToggleFixture()
        let mute = f.mute[0]
        let key = KeyMouseRecorder()
        key.onKeyEvent = { code in
            if code == AccessibilityChannel.trackMuteKeyCode {
                f.builder.setAttribute(mute, kAXValueAttribute as String, 1)
            }
        }
        // Default performAction (nil): AXPress records + returns true but NEVER
        // flips a checkbox — modelling Logic's no-op mute press.
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        #expect(obj?["action"] as? String == "keyboard-mute")
        let v1 = try #require(boolValue(f, mute))
        #expect(v1)
        // The natural-primary AXPress was still tried first (its return ignored)…
        #expect(f.builder.actionCalls.contains {
            $0.elementID == f.builder.elementID(mute) && $0.action == kAXPressAction as String
        })
        // …and the rung that LANDED it was the 'm' key command, ZERO mouse.
        #expect(key.keyEvents.contains(AccessibilityChannel.trackMuteKeyCode))
        #expect(key.mouseEvents.isEmpty)
    }

    @Test("mute fails closed (State C) when the keyboard rung does not flip — no coordinate fallback")
    func muteFailsClosedNoCoordinateFallback() async throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder() // records the key but never flips the value
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "ax_write_failed")
        let v1 = try #require(boolValue(f, f.mute[0]))
        #expect(!v1)
        // The key WAS attempted (selection was exclusive) but nothing flipped —
        // and CRUCIALLY no coordinate rung ran to "rescue" it.
        #expect(key.keyEvents.contains(AccessibilityChannel.trackMuteKeyCode))
        #expect(key.mouseEvents.isEmpty)
    }

    // MARK: - Arm: user-assigned "Toggle Track Record Enable" key command

    private func expectTerminalWithoutHumanRecovery(
        _ result: ChannelResult,
        bannedInstructions: [String] = []
    ) throws {
        #expect(!result.isSuccess)
        let obj = try #require(object(result.message))
        let terminal = try #require(obj["terminal"] as? Bool)
        let humanRequired = try #require(obj["human_intervention_required"] as? Bool)
        #expect(terminal)
        #expect(obj["terminal_scope"] as? String == "mcp_request_only")
        #expect(!humanRequired)
        #expect(obj["human_intervention_requests"] as? Int == 0)
        #expect(obj["human_dependent_transitions"] as? Int == 0)

        let hint = try #require(obj["hint"] as? String)
        for instruction in bannedInstructions {
            #expect(!hint.localizedCaseInsensitiveContains(instruction))
        }
    }

    @Test("#1403 arm failure diagnostics terminate without human recovery instructions")
    func armFailureDiagnosticsTerminateWithoutHumanRecovery() async throws {
        do {
            let f = makeToggleFixture()
            let channel = makeChannel(f, keyRuntime: KeyMouseRecorder().runtime())
            let result = await channel.execute(
                operation: "track.set_arm", params: ["index": "0", "enabled": "true"]
            )
            try expectTerminalWithoutHumanRecovery(
                result,
                bannedInstructions: ["assign it", "set LOGIC_PRO", "switch to", "retry"]
            )
        }

        do {
            let f = makeToggleFixture()
            let textField = f.builder.element(9501)
            f.builder.setAttribute(textField, kAXRoleAttribute as String, kAXTextFieldRole as String)
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, textField)
            let channel = makeChannel(f, keyRuntime: KeyMouseRecorder().runtime())
            let result = await channel.execute(
                operation: "track.set_arm", params: ["index": "0", "enabled": "true"]
            )
            try expectTerminalWithoutHumanRecovery(
                result,
                bannedInstructions: ["click", "dismiss", "retry"]
            )
        }

        do {
            let f = makeToggleFixture()
            let result = AccessibilityChannel.defaultSetTrackToggle(
                params: ["index": "0", "enabled": "true"],
                button: "Record",
                runtime: f.builder.makeLogicRuntime(
                    appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
                ),
                keyRuntime: KeyMouseRecorder().runtime(),
                processRuntime: noopProcessRuntime(),
                environment: ["LOGIC_PRO_MCP_ARM_KEYCODE": "not-a-number"]
            )
            try expectTerminalWithoutHumanRecovery(
                result,
                bannedInstructions: ["fix ", "unset", "retry"]
            )
        }

        do {
            let f = makeToggleFixture()
            guard case let .resolved(armCode, _) = AccessibilityChannel.resolveArmChord() else {
                Issue.record("default arm chord must resolve")
                return
            }
            let key = KeyMouseRecorder()
            key.onFlaggedKey = { code, _ in
                if code == armCode {
                    f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, 1)
                }
            }
            let channel = makeChannel(f, keyRuntime: key.runtime())
            let result = await channel.execute(
                operation: "track.set_arm", params: ["index": "0", "enabled": "true"]
            )
            try expectTerminalWithoutHumanRecovery(
                result,
                bannedInstructions: ["stop the recording", "assign that command", "retry"]
            )
        }
    }

    @Test("arm: exclusive-select + configurable Ctrl+Shift+E chord flips → State A keyboard-arm, ZERO mouse")
    func armKeyboardActuatorFlipsStateA() async throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        guard case let .resolved(armCode, armFlags) = AccessibilityChannel.resolveArmChord() else {
            Issue.record("default arm chord must resolve to a valid code + modifier flags")
            return
        }
        let key = KeyMouseRecorder()
        // Correct "Toggle Track Record Enable": flips the track's record-enable,
        // does NOT touch the transport Record checkbox.
        key.onFlaggedKey = { code, _ in
            if code == armCode { f.builder.setAttribute(arm, kAXValueAttribute as String, 1) }
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        #expect(obj?["action"] as? String == "keyboard-arm")
        #expect(obj?["button"] as? String == "Record")
        let v1 = try #require(boolValue(f, arm))
        #expect(v1)
        // The RESOLVED chord (code + modifier flags) was posted, ZERO mouse, and
        // no bare-key path was used.
        #expect(key.flaggedKeyEvents.contains { $0.code == armCode && $0.flags == armFlags })
        #expect(key.keyEvents.isEmpty)
        #expect(key.mouseEvents.isEmpty)
        // Honesty: transport did not start recording.
        let v2 = try #require(boolValue(f, f.recordCheckbox))
        #expect(!v2)
    }

    @Test("arm fails closed (State C) with a terminal readback diagnostic")
    func armFailClosedWithKeyCommandHint() async throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder() // records the chord but never flips arm
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "ax_write_failed")
        // The body is terminal and preserves the input-source suffix as diagnostics only.
        let body = "record-arm readback never matched after the configured key chord; the invocation "
            + "terminated without posting another key and no verified arm change is claimed."
        let hint = try #require(obj?["hint"] as? String)
        #expect(hint.hasPrefix(body))
        // Whatever follows the body is the input-source explanation or nothing at all — never
        // other text. Computed by dropping the body itself, not a lookalike literal: an earlier
        // version of this assertion dropped a different string's length and compared garbage.
        let suffix = String(hint.dropFirst(body.count))
        // 2026-12-08: or the key-command sentence naming the active input source.
        #expect(suffix.isEmpty || suffix.contains("macOS input source")
            || suffix.hasPrefix(" Key command not observed after "))
        #expect(key.mouseEvents.isEmpty)
    }

    /// #2042: Logic ships Control-R for the command, but that chord can belong to another command on this Mac. The one Logic
    /// has assigned is posted, and nothing when there is none.
    @Test("arm: the chord Logic has assigned and no other, or an override alone",
          arguments: ["factory", "setup", "other", "override", "none", "unreadable"])
    func armPostsTheAssignedChordOnly(_ scenario: String) throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let assigned: ArmKeyAssignment = switch scenario {
        case "factory": .chord(15, .maskControl)
        case "setup": .chord(14, [.maskControl, .maskShift])
        case "other", "override": .chord(3, [.maskControl, .maskAlternate, .maskCommand])
        case "none": .unassigned
        default: .unreadable
        }
        let wanted: (code: CGKeyCode, flags: CGEventFlags)? = switch assigned {
        case _ where scenario == "override": (0, .maskAlternate)
        case let .chord(code, flags): (code, flags)
        default: nil
        }
        key.armKeyAssignment = { assigned }
        key.onFlaggedKey = { code, flags in
            if let wanted, code == wanted.code, flags == wanted.flags {
                f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1)
            }
        }
        let result = AccessibilityChannel.defaultSetTrackToggle(
            params: ["index": "0", "enabled": "true"], button: AXLocalePolicy.trackRecordButton.canonical,
            runtime: f.builder.makeLogicRuntime(appElement: f.app), keyRuntime: key.runtime(),
            processRuntime: noopProcessRuntime(),
            environment: scenario == "override" ? [AccessibilityChannel.armKeyCodeEnvVar: "0",
                AccessibilityChannel.armKeyModifiersEnvVar: "option"] : [:])
        let body = try #require(object(result.message))
        #expect(body["state"] as? String == (wanted == nil ? "C" : "A"), "\(result.message)")
        #expect(key.flaggedKeyEvents.map(\.code) == (wanted.map { [$0.code] } ?? []))
        #expect(key.keyEvents.isEmpty && key.mouseEvents.isEmpty)
        if wanted == nil {
            #expect(body["error"] as? String == "arm_key_config_invalid")
            #expect(body["arm_key_config"] as? String == (scenario == "none" ? "unassigned" : "unreadable"))
        }
    }

    @Test("setup_arm_key keeps a key that is assigned already, and an override wins")
    func armSetupChord() {
        let shipped = ArmKeyAssignment.chord(15, .maskControl), code = AccessibilityChannel.defaultArmKeyCode
        let configured = AccessibilityChannel.ArmChordResolution.resolved(code: code, flags: AccessibilityChannel.defaultArmModifiers)
        #expect(AccessibilityChannel.armChordForSetup(shipped, environment: [:]) == .resolved(code: 15, flags: .maskControl))
        #expect(AccessibilityChannel.armChordForSetup(.unassigned, environment: [:]) == configured)
        #expect(AccessibilityChannel.armChordForSetup(.unreadable, environment: [:]) == configured)
        #expect(AccessibilityChannel.armChordForSetup(.chord(15, []), environment: [:]) == configured, "a bare key is never posted")
        #expect(AccessibilityChannel.armChordForSetup(shipped, environment: [AccessibilityChannel.armKeyCodeEnvVar: "3"])
            == .resolved(code: 3, flags: AccessibilityChannel.defaultArmModifiers))
    }

    @Test("arm: Logic's key command table is read as Logic writes it")
    func armKeyAssignmentReadsLogicsTable() {
        func table(_ modifier: Int, _ flags: Int, _ key: Int) -> [String: Any] {
            ["7": ["Modifier": 0, "Flags": 0, "Key": 114, "CharCode": 114],
             ArmKeyAssignment.command: ["Modifier": modifier, "Flags": flags, "Key": key, "CharCode": flags == 0 ? key : 0]]
        }
        func read(_ table: [String: Any]?, _ layout: LayoutKeyResolver = .us) -> ArmKeyAssignment { .read(table, layout: layout) }
        #expect(read(table(4, 0, 114)) == .chord(15, .maskControl))
        #expect(read(table(5, 0, 101)) == .chord(14, [.maskControl, .maskShift]))
        #expect(read(table(44, 0, 101)) == .chord(14, [.maskControl, .maskAlternate, .maskCommand]))
        #expect(read(table(4, 1, 82)) == .chord(82, .maskControl), "keypad 0, learned by position")
        #expect(read(table(4, 1, 15)) == .chord(15, .maskControl), "the R key, learned by position")
        let moved = LayoutKeyResolver(typedCharacter: { $0 == 12 ? "r" : nil }, layoutID: { "test" })
        #expect(read(table(4, 1, 15), moved) == .unreadable, "another key types r here, and the post would go to that one")
        #expect(read(table(64, 0, 101)) == .unreadable, "an unknown modifier bit")
        #expect(read(table(4, 0, 63233)) == .unreadable, "a key with no character position")
        #expect(read(["7": ["Modifier": 0, "Flags": 0, "Key": 114, "CharCode": 114]]) == .unassigned)
        #expect(read([:]) == .unreadable)
        #expect(read(nil) == .unreadable)
        #expect(ArmKeyAssignment.read(nil, usesShippedKeys: true, layout: .us) == .chord(15, .maskControl), "a Logic never closed yet")
        let presets = "/Applications/Logic Pro.app/Contents/Resources/Key Commands/"
        for (preset, touched, shipped) in [(presets + "U.S..logikcs", false, true), (presets + "German.logikcs", false, true),
                                           (presets + "U.S..logikcs", true, false), (presets + "• Pro Tools.logikcs", false, false),
                                           ("/Users/me/Music/Audio Music Apps/Key Commands/Mine.logikcs", false, false)] {
            #expect(ArmKeyAssignment.usesShippedKeys(preset: preset, touched: touched) == shipped, "\(preset) \(touched)")
        }
        #expect(!ArmKeyAssignment.usesShippedKeys(preset: nil, touched: nil))
    }

    @Test("arm: a track on which Logic shows no R is named as such, with nothing posted")
    func armNamesATrackWithoutRecordButton() async throws {
        let f = makeToggleFixture()
        f.builder.setAttribute(f.arm[0], kAXDescriptionAttribute as String, "Input Monitoring")
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())
        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])
        let body = try #require(object(result.message))
        #expect(body["arm_error"] as? String == "no_record_button_on_track")
        let writeAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(try #require(body["hint"] as? String).contains("audio device"))
        #expect(key.flaggedKeyEvents.isEmpty)
    }

    @Test("arm honesty: a key that starts transport RECORDING fails closed, never a false arm")
    func armFailsClosedWhenKeyStartsRecording() async throws {
        let f = makeToggleFixture()
        guard case let .resolved(armCode, _) = AccessibilityChannel.resolveArmChord() else {
            Issue.record("default arm chord must resolve")
            return
        }
        let key = KeyMouseRecorder()
        // Mis-assigned key = transport Record: it starts recording (control-bar
        // Record → 1) and does NOT arm the track.
        key.onFlaggedKey = { code, _ in
            if code == armCode { f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, 1) }
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "ax_write_failed")
        let v1 = try #require(obj?["recording_started"] as? Bool)
        #expect(v1)
        let hint = obj?["hint"] as? String ?? ""
        #expect(hint.contains("transport recording"))
        #expect(hint.contains("effect is preserved"))
        #expect(hint.contains("terminated without posting a recovery key"))
        // The arm checkbox was never (falsely) claimed armed.
        let v2 = try #require(boolValue(f, f.arm[0]))
        #expect(!v2)
        #expect(key.mouseEvents.isEmpty)
    }

    // MARK: - #413 arm-key auto-setup verifier is CHORD-ONLY

    private func armVerifyRuntimes(
        _ f: ToggleFixture,
        key: KeyMouseRecorder,
        performAction: (@Sendable (AXUIElement, String) -> Bool)? = nil
    ) -> (AXLogicProElements.Runtime, AXMouseHelper.Runtime, ProcessUtils.Runtime) {
        let logic = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: performAction
        )
        return (logic, key.runtime(), noopProcessRuntime())
    }

    @Test("#413 arm-setup verify: a chord-driven arm flip (and restore) is proven → .verified")
    func armSetupVerifyReturnsVerifiedOnChordDrivenFlip() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()
        // The chord TOGGLES record-enable (Logic's "Toggle Track Record Enable").
        key.onFlaggedKey = { code, _ in
            guard code == 14 else { return }
            let armedNow = (f.builder.attributeValue(arm, kAXValueAttribute as String) as? NSNumber)?.intValue == 1
            f.builder.setAttribute(arm, kAXValueAttribute as String, armedNow ? 0 : 1)
        }
        let (logic, keyRuntime, proc) = armVerifyRuntimes(f, key: key)
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: proc
        )
        #expect(result == .verified)
        // Flip + restore = two chord posts; arm ends back at its prior value; no
        // bare key and no mouse ever.
        #expect(key.flaggedKeyEvents.allSatisfy { $0.code == 14 && $0.flags == [.maskControl, .maskShift] })
        let armedAfter = try #require(boolValue(f, arm))
        #expect(!armedAfter)
        #expect(key.keyEvents.isEmpty)
        #expect(key.mouseEvents.isEmpty)
    }

    @Test("#413 arm-setup verify is CHORD-ONLY: a non-chord path that would flip arm is IGNORED → .unmapped")
    func armSetupVerifyIgnoresNonChordArmFlip() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()   // the chord does nothing (mapping absent)
        // AXPress on the arm checkbox WOULD flip it — but the chord-only verify
        // must never press it, so arm stays put and no existing mapping is
        // (falsely) claimed. Regression guard: driving the full toggle ladder here
        // would let a non-chord rung fabricate the flip and report a false State A.
        let (logic, keyRuntime, proc) = armVerifyRuntimes(f, key: key) { element, action in
            if element == arm, action == kAXPressAction as String {
                f.builder.setAttribute(arm, kAXValueAttribute as String, 1)
            }
            return true
        }
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: proc
        )
        #expect(result == .unmapped)
        // Never flipped — AXPress was never invoked on the arm checkbox.
        let armedAfter = try #require(boolValue(f, arm))
        #expect(!armedAfter)
        #expect(!f.builder.actionCalls.contains {
            $0.elementID == f.builder.elementID(arm) && $0.action == kAXPressAction as String
        })
    }

    @Test("#413 arm-setup verify: an unmapped chord (no flip) → .unmapped, never a false State A")
    func armSetupVerifyReturnsUnmappedWhenChordDoesNotFlip() throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()   // records the chord but never flips arm
        let (logic, keyRuntime, proc) = armVerifyRuntimes(f, key: key)
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: proc
        )
        #expect(result == .unmapped)
        // The chord WAS posted (chord-only actuation) — it simply did not flip arm.
        #expect(!key.flaggedKeyEvents.isEmpty)
        let armedAfter = try #require(boolValue(f, f.arm[0]))
        #expect(!armedAfter)
    }

    /// Causality guard (#413): if the arm read is ALREADY at the target before any
    /// post (an external flip between the setup read and the chord) and the chord
    /// itself is a no-op, the verifier must NOT fabricate success — it requires a
    /// chord-caused transition, so it never credits the pre-existing state.
    @Test("#413 arm-setup verify: arm already at target with a no-op chord is NOT credited → not .verified")
    func armSetupVerifyDoesNotCreditPreExistingArmState() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()   // the chord is a no-op (mapping absent)
        // Publish the arm value as 0 on the FIRST read (setup captures current=0,
        // so expected=1) then flip it to 1 for every read after — modelling an
        // EXTERNAL flip to the target that arrives before the chord could cause it.
        final class ArmReadFlip: @unchecked Sendable {
            let arm: AXUIElement
            var reads = 0
            init(arm: AXUIElement) { self.arm = arm }
            func value(_ element: AXUIElement, _ attribute: String) -> AnyObject?? {
                guard element == arm, attribute == kAXValueAttribute as String else { return nil }
                reads += 1
                return .some(NSNumber(value: reads > 1))
            }
        }
        let reader = ArmReadFlip(arm: arm)
        let logic = f.builder.makeLogicRuntime(
            appElement: f.app,
            attributeValueHandler: { reader.value($0, $1) },
            setAttributeHandler: nil,
            performActionHandler: nil
        )
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: key.runtime(), processRuntime: noopProcessRuntime()
        )
        // Arm was already at `expected` before any post + the chord did nothing, so
        // NO chord-caused transition occurred → not credited (never .verified).
        #expect(result != .verified)
        #expect(result == .couldNotPost)
    }

    /// Causality guard (#413): a FAILED chord post (postFlaggedKeyEvent returns
    /// false) must NOT be credited even if arm transitions to the target right
    /// after — only a successful post enables the late-publish credit.
    @Test("#413 arm-setup verify: a failed post + external arm flip is NOT credited → not .verified")
    func armSetupVerifyDoesNotCreditFailedPostWithExternalFlip() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()
        key.flaggedKeyPostSucceeds = false   // every chord post FAILS
        // An external agent flips arm to the target coincident with the (failed)
        // post — the failed post must not be credited as chord causality.
        key.onFlaggedKey = { code, _ in
            guard code == 14 else { return }
            f.builder.setAttribute(arm, kAXValueAttribute as String, 1)
        }
        let (logic, keyRuntime, proc) = armVerifyRuntimes(f, key: key)
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: proc
        )
        // A failed post that couldn't establish a causal transition is could-not-post.
        #expect(result == .couldNotPost)
    }

    /// #415 verify-causality: an external record-enable change landing INSIDE the
    /// post-observation window of a genuine (successful) post can be credited as
    /// the chord's late flip by the FLIP leg alone — but end-to-end `.verified`
    /// additionally requires the RESTORE leg to observe a second, opposite,
    /// chord-correlated transition. With an unmapped chord the restore leg posts
    /// and observes nothing, so a SINGLE external interference degrades to
    /// `.partialRestore` (fail-closed; never proceeds to GUI assignment), never a
    /// false `.verified`. This pins the two-transition requirement: it FAILS if
    /// `.verified` is ever weakened to credit the flip leg alone.
    @Test("#415 arm-setup verify: external flip inside the observe window of an unmapped chord → .partialRestore, never .verified")
    func armSetupVerifySingleExternalFlipInObserveWindowIsNeverVerified() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()
        // The chord is UNMAPPED. An external agent flips arm to the target right
        // after the FIRST successful post (indistinguishable, to observation, from
        // a late chord flip). It never flips back, so the restore leg — the second
        // confirming transition — cannot be satisfied by the unmapped chord.
        final class OneShot: @unchecked Sendable { var fired = false }
        let external = OneShot()
        key.onFlaggedKey = { code, _ in
            guard code == 14, !external.fired else { return }
            external.fired = true
            f.builder.setAttribute(arm, kAXValueAttribute as String, 1)
        }
        let (logic, keyRuntime, proc) = armVerifyRuntimes(f, key: key)
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: proc
        )
        #expect(result != .verified)
        guard case .partialRestore = result else {
            Issue.record("expected .partialRestore, got \(result)")
            return
        }
    }

    /// #415 verify-causality: the settle-gap variant. The first successful post of
    /// an unmapped chord observes no flip; the external change lands in the SETTLE
    /// gap between attempts, so the next attempt's late-publish (double-toggle)
    /// guard credits the flip leg. The restore leg still observes no chord-caused
    /// transition → `.partialRestore`, never `.verified`.
    @Test("#415 arm-setup verify: external flip in the settle gap (late-publish credit) → .partialRestore, never .verified")
    func armSetupVerifySettleGapExternalFlipIsNeverVerified() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()   // unmapped: posts succeed, chord moves nothing
        // Fire the external flip on the SETTLE sleep (200_000µs) — after the first
        // observation window expired, before the next attempt's loop-top guard.
        final class OneShot: @unchecked Sendable { var fired = false }
        let external = OneShot()
        let keyRuntime = AXMouseHelper.Runtime(
            postMouseEvent: { _, _, _ in true },
            postKeyEvent: { _ in true },
            postUnicodeScalar: { _ in false },
            sleepMicros: { us in
                guard us == AccessibilityChannel.syntheticKeyRetrySettleMicros, !external.fired else { return }
                external.fired = true
                f.builder.setAttribute(arm, kAXValueAttribute as String, 1)
            },
            postFlaggedKeyEvent: { code, _ in
                key.flaggedKeyEvents.append((code, [.maskControl, .maskShift]))
                return true
            }
        )
        let logic = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
        )
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: noopProcessRuntime()
        )
        #expect(result != .verified)
        guard case .partialRestore = result else {
            Issue.record("expected .partialRestore, got \(result)")
            return
        }
    }

    /// Deadline safety (#413): if the flip post happened and the command deadline
    /// then fires, the restore chord is NOT posted (no new key after the deadline);
    /// the verifier reports honestly (partial restore), never a clean State A.
    @Test("#413 arm-setup verify: cancelled after the flip skips the restore post → .partialRestore")
    func cancellationBeforeRestorePostLeavesHonestNotRestored() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()
        final class Deadline: @unchecked Sendable { var fired = false }
        let deadline = Deadline()
        // The chord flips arm — and the command deadline fires coincident with the
        // flip, so the restore post must be skipped.
        key.onFlaggedKey = { code, _ in
            guard code == 14 else { return }
            let armedNow = (f.builder.attributeValue(arm, kAXValueAttribute as String) as? NSNumber)?.intValue == 1
            f.builder.setAttribute(arm, kAXValueAttribute as String, armedNow ? 0 : 1)
            deadline.fired = true
        }
        let (logic, keyRuntime, proc) = armVerifyRuntimes(f, key: key)
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: proc,
            isCancelled: { deadline.fired }
        )
        #expect(result == .partialRestore(detail: "record-enable was flipped to test the chord but could not be restored"))
        // Only the flip chord was posted — the restore post was skipped after the deadline.
        #expect(key.flaggedKeyEvents.count == 1)
    }

    /// Verifier partial-restore (#413): the chord flips arm AND (as a
    /// mis-mapped side effect) turns transport Record on, and the Record checkbox
    /// cannot be pressed back off — so the transport state cannot be restored and
    /// the verifier reports `.partialRestore`, never a clean flip.
    @Test("#413 arm-setup verify: transport recording state cannot be restored → .partialRestore")
    func armSetupVerifyTransportRestoreFailureIsPartialRestore() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let key = KeyMouseRecorder()
        key.onFlaggedKey = { code, _ in
            guard code == 14 else { return }
            let armedNow = (f.builder.attributeValue(arm, kAXValueAttribute as String) as? NSNumber)?.intValue == 1
            f.builder.setAttribute(arm, kAXValueAttribute as String, armedNow ? 0 : 1)
            // The mis-mapped chord also turns transport Record ON.
            f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, 1)
        }
        // performAction is nil → the Record-checkbox press is a no-op, so transport
        // cannot be restored to its captured prior (off).
        let (logic, keyRuntime, proc) = armVerifyRuntimes(f, key: key)
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime, processRuntime: proc
        )
        #expect(result == .partialRestore(detail: "the transport recording state could not be restored"))
    }

    /// Verifier partial-restore (#413): the chord flips arm cleanly, but
    /// the prior track selection cannot be reinstated (the drive exclusive-selected
    /// track 0, and re-selecting track 1 is refused) — so the verifier reports
    /// `.partialRestore`, never a clean flip.
    @Test("#413 arm-setup verify: prior track selection cannot be restored → .partialRestore")
    func armSetupVerifySelectionRestoreFailureIsPartialRestore() throws {
        // Track 1 was selected. The drive selects track 0, the arm flip and its return succeed, and then Logic takes no
        // write that would select track 1 again.
        let f = makeToggleFixture(trackCount: 2, selected: [1])
        let arm = f.arm[0]
        let header0 = f.headers[0], header1 = f.headers[1]
        let key = KeyMouseRecorder()
        key.onFlaggedKey = { code, _ in
            guard code == 14 else { return }
            let armedNow = (f.builder.attributeValue(arm, kAXValueAttribute as String) as? NSNumber)?.intValue == 1
            f.builder.setAttribute(arm, kAXValueAttribute as String, armedNow ? 0 : 1)
        }
        let logic = f.builder.makeLogicRuntime(
            appElement: f.app,
            attributeValueHandler: nil,
            setAttributeHandler: { element, attribute, value in
                if attribute == kAXSelectedChildrenAttribute as String, let rows = value as? [AXUIElement] {
                    guard rows == [header0] else { return false }
                    f.builder.setAttribute(header0, kAXSelectedAttribute as String, true)
                    f.builder.setAttribute(header1, kAXSelectedAttribute as String, false)
                }
                if attribute == kAXSelectedAttribute as String, element == header1 { return false }
                f.builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: nil
        )
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: key.runtime(), processRuntime: noopProcessRuntime()
        )
        #expect(result == .partialRestore(detail: "the prior track selection could not be restored"))
    }

    // MARK: - Toggle-from-read + selection guard

    @Test("toggle-from-read: already at desired → verified no-op with ZERO actuation")
    func toggleFromReadIsVerifiedNoOp() async throws {
        let f = makeToggleFixture()
        f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) // already muted
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        #expect(obj?["action"] as? String == "no-op")
        // No rung ran: no AXPress on the checkbox, no key, no mouse.
        // Mutation-check: dropping the toggle-from-read short-circuit would fire
        // the ladder and populate these.
        #expect(!f.builder.actionCalls.contains {
            $0.elementID == f.builder.elementID(f.mute[0]) && $0.action == kAXPressAction as String
        })
        #expect(key.keyEvents.isEmpty)
        #expect(key.mouseEvents.isEmpty)
    }

    @Test("toggle-from-read: unknown string is unreadable, never a false no-op State A")
    func unknownStringTrackValueFailsClosed() async throws {
        let f = makeToggleFixture()
        f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, "unavailable")
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(
            operation: "track.set_mute", params: ["index": "0", "enabled": "false"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "ax_write_failed")
        #expect(key.keyEvents.count == 3)
        #expect(key.flaggedKeyEvents.count == 0)
    }

    @Test("exclusive-selection guard: ambiguous selection blocks the key (no wrong-track toggle)")
    func exclusiveSelectionGuardBlocksKey() async throws {
        // Two tracks, BOTH reporting selected. Keyboard mute would act on the
        // selected track(s) — so with selection non-exclusive the guard MUST
        // refuse to post the key, and the op fails closed.
        let f = makeToggleFixture(trackCount: 2, selected: [0, 1])
        let key = KeyMouseRecorder()
        key.onKeyEvent = { code in
            // If the guard were broken and this fired, it would fabricate a flip.
            if code == AccessibilityChannel.trackMuteKeyCode {
                f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            }
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        // The load-bearing guard assertion: the key was NEVER posted because
        // selection could not be proven exclusive, so no track was toggled.
        #expect(key.keyEvents.isEmpty)
        #expect(key.mouseEvents.isEmpty)
        let v1 = try #require(boolValue(f, f.mute[0]))
        #expect(!v1)
    }

    @Test("frontmost guard: mute, solo, and arm refuse when Logic never becomes frontmost")
    func syntheticTrackKeysRefuseWhenLogicIsNotFrontmost() async throws {
        for operation in ["track.set_mute", "track.set_solo", "track.set_arm"] {
            let f = makeToggleFixture()
            let key = KeyMouseRecorder()
            let target: AXUIElement
            switch operation {
            case "track.set_mute": target = f.mute[0]
            case "track.set_solo": target = f.solo[0]
            default: target = f.arm[0]
            }
            key.onKeyEvent = { _ in
                f.builder.setAttribute(target, kAXValueAttribute as String, 1)
            }
            key.onFlaggedKey = { _, _ in
                f.builder.setAttribute(target, kAXValueAttribute as String, 1)
            }
            let channel = makeChannel(
                f, keyRuntime: key.runtime(), logicIsFrontmost: { false }
            )

            let result = await channel.execute(
                operation: operation, params: ["index": "0", "enabled": "true"]
            )

            #expect(!result.isSuccess)
            let obj = object(result.message)
            #expect((obj?["state"] as? String)! == "C")
            #expect((obj?["error"] as? String)! == "logic_not_frontmost")
            #expect(key.keyEvents.isEmpty)
            #expect(key.flaggedKeyEvents.isEmpty)
            #expect(!boolValue(f, target)!)
        }
    }

    @Test("frontmost settle: delayed frontmost stabilizes, activates once, then mute lands as State B frontmost_changed")
    func delayedStableFrontmostAllowsSyntheticTrackKeyAfterOneActivation() async throws {
        let f = makeToggleFixture()
        let frontmost = FrontmostProbe(falseReads: 3)
        let activation = ActivationProbe()
        let key = KeyMouseRecorder()
        key.onKeyEvent = { code in
            if code == AccessibilityChannel.trackMuteKeyCode {
                f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            }
        }
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            activateLogicPro: { activation.activate() },
            logicIsFrontmost: { frontmost.read() }
        )

        let result = await channel.execute(
            operation: "track.set_mute", params: ["index": "0", "enabled": "true"]
        )

        #expect(result.isSuccess)
        let obj = object(result.message)
        // #1906: Logic had to be activated for the key, so the click-free contract broke: State B.
        #expect((obj?["state"] as? String)! == "B")
        #expect(obj?["reason"] as? String == "frontmost_changed")
        #expect(obj?["route"] as? String == "keyboard_key_command")
        let frontmostChanged = try #require(obj?["frontmost_changed"] as? Bool)
        #expect(frontmostChanged)
        #expect((obj?["action"] as? String)! == "keyboard-mute")
        #expect(key.keyEvents == [AccessibilityChannel.trackMuteKeyCode])
        #expect(activation.calls == 1)
        #expect(frontmost.checks >= 8)
        #expect(boolValue(f, f.mute[0])!)
    }

    // MARK: - Configurable arm keycode

    // MARK: - #7 configurable arm chord: config errors fail closed, never fall open

    /// Helper: does `resolveArmChord` return `.resolved` satisfying `check`?
    private func resolvedChord(
        _ env: [String: String],
        _ check: (CGKeyCode, CGEventFlags) -> Bool
    ) -> Bool {
        if case let .resolved(code, flags) = AccessibilityChannel.resolveArmChord(environment: env) {
            return check(code, flags)
        }
        return false
    }

    @Test("#7 arm chord resolution: absent→default; valid→parsed; bad keycode / unknown modifier → config error; empty → bare")
    func armChordResolutionContract() {
        #expect(AccessibilityChannel.defaultArmKeyCode == 14)

        // Row: ABSENT → default Ctrl+Shift+E (14). Force-unwrapped via closure so
        // the assertion is live (never a DEAD `optionalBool == true`).
        #expect(resolvedChord([:]) { code, flags in
            code == 14 && flags.contains(.maskControl) && flags.contains(.maskShift)
                && !flags.contains(.maskCommand) && !flags.contains(.maskAlternate)
        })
        #expect(AccessibilityChannel.defaultArmModifiers == [.maskControl, .maskShift])

        // Row: present + valid keycode + valid modifier list → parsed.
        #expect(resolvedChord([
            "LOGIC_PRO_MCP_ARM_KEYCODE": "60",
            "LOGIC_PRO_MCP_ARM_KEY_MODIFIERS": "command, option"
        ]) { code, flags in
            code == 60 && flags.contains(.maskCommand) && flags.contains(.maskAlternate)
                && !flags.contains(.maskControl)
        })

        // Row: `ARM_KEYCODE=not-a-number` → INVALID (no silent fallback to 14).
        #expect({
            if case .invalidKeyCode = AccessibilityChannel.resolveArmChord(
                environment: ["LOGIC_PRO_MCP_ARM_KEYCODE": "not-a-number"]
            ) { return true }
            return false
        }())

        // Row: `ARM_KEY_MODIFIERS=controle,shft` (typos) → INVALID (no dropped tokens).
        #expect({
            if case .invalidModifierToken = AccessibilityChannel.resolveArmChord(
                environment: ["LOGIC_PRO_MCP_ARM_KEY_MODIFIERS": "controle,shft"]
            ) { return true }
            return false
        }())

        // Row: `ARM_KEY_MODIFIERS=` (present-empty) → resolved as a BARE key (no
        // flags). The arm PATH then refuses this as unsafe (see behavioral test).
        #expect(resolvedChord(["LOGIC_PRO_MCP_ARM_KEY_MODIFIERS": ""]) { _, flags in
            flags.isEmpty
        })
    }

    @Test("#7 arm path fails closed (arm_key_config_invalid) on an unparseable keycode override — key NOT posted")
    func armRefusesInvalidKeycodeConfig() {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let logic = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
        )
        let result = AccessibilityChannel.defaultSetTrackToggle(
            params: ["index": "0", "enabled": "true"],
            button: "Record",
            runtime: logic,
            keyRuntime: key.runtime(),
            processRuntime: noopProcessRuntime(),
            environment: ["LOGIC_PRO_MCP_ARM_KEYCODE": "not-a-number"]
        )
        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "arm_key_config_invalid")
        // The chord was never posted — a fail-open default would have posted 14.
        #expect(key.flaggedKeyEvents.isEmpty)
        #expect(!boolValue(f, f.arm[0])!)
    }

    @Test("#7 arm path refuses a BARE (no-modifier) key override as unsafe — key NOT posted")
    func armRefusesBareKeyConfig() {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let logic = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
        )
        let result = AccessibilityChannel.defaultSetTrackToggle(
            params: ["index": "0", "enabled": "true"],
            button: "Record",
            runtime: logic,
            keyRuntime: key.runtime(),
            processRuntime: noopProcessRuntime(),
            environment: ["LOGIC_PRO_MCP_ARM_KEY_MODIFIERS": ""]  // present-empty → bare
        )
        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "arm_key_config_invalid")
        #expect(key.flaggedKeyEvents.isEmpty)
        #expect(key.keyEvents.isEmpty)
    }

    // MARK: - #3 double-toggle halt barrier

    @Test("#3 halt barrier: rung-1 flips but its poll misses ⇒ rung-2 is NOT fired, result State A (no toggle-back)")
    func haltBarrierStopsSecondRungAfterLatePress() {
        // Scripted read-back: the barrier BEFORE the press reads 0 (proceed); the
        // press's poll MISSES (injected false); then — modelling an AXValue that
        // published only after the press poll window — the barrier BEFORE the
        // keyboard rung reads 1 (== desired) and HALTS. A ladder without the
        // barrier would advance and fire (toggle back) the keyboard rung.
        var pressFired = false
        var keyboardFired = false
        let press: AccessibilityChannel.TrackToggleRung = ("press", 250, { _ in
            pressFired = true
            return .actuated
        })
        let keyboard: AccessibilityChannel.TrackToggleRung = ("keyboard-mute", 600, { _ in
            keyboardFired = true
            return .actuated
        })
        let reads: [Bool?] = [false, true]  // barrier-before-press, barrier-before-keyboard
        var idx = 0
        let outcome = AccessibilityChannel.runTrackToggleLadder(
            rungs: [press, keyboard],
            desired: true,
            readValue: {
                defer { idx += 1 }
                return reads[min(idx, reads.count - 1)]
            },
            pollMatched: { _ in false }  // press poll MISSES
        )

        #expect(pressFired)
        #expect(!keyboardFired)  // ← load-bearing: barrier halted before rung-2
        #expect({
            if case .landed(let action) = outcome { return action == "press" }
            return false
        }())
    }

    @Test("cold-start retry: first synthetic key misses, second lands → State A")
    func syntheticKeyRetryRecoversColdStartMiss() {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let activation = ActivationProbe()
        key.onKeyEvent = { _ in
            if key.keyEvents.count == 2 {
                f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            }
        }
        let runtime = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
        )
        let readValue = { boolValue(f, f.mute[0]) }
        let outcome = AccessibilityChannel.runTrackToggleLadder(
            rungs: AccessibilityChannel.trackToggleLadder(
                button: f.mute[0],
                buttonName: "Mute",
                index: 0,
                desired: true,
                readValue: readValue,
                runtime: runtime,
                keyRuntime: key.runtime(),
                processRuntime: noopProcessRuntime(activateLogicPro: { activation.activate() })
            ),
            desired: true,
            readValue: readValue,
            pollMatched: { _ in readValue() == true }
        )

        #expect({
            if case .landed(let action) = outcome { return action == "keyboard-mute" }
            return false
        }())
        #expect(key.keyEvents.count == 2)
        // Logic already owns the keyboard (the process double reads frontmost): nothing to activate.
        #expect(activation.calls == 0)
    }

    @Test("retry halt barrier: late first post lands → no second synthetic key")
    func syntheticKeyRetryFreshReadPreventsDoubleToggle() throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let activation = ActivationProbe()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
        }
        let runtime = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
        )
        let readValue = { boolValue(f, f.mute[0]) }
        let outcome = AccessibilityChannel.runTrackToggleLadder(
            rungs: AccessibilityChannel.trackToggleLadder(
                button: f.mute[0],
                buttonName: "Mute",
                index: 0,
                desired: true,
                readValue: readValue,
                runtime: runtime,
                keyRuntime: key.runtime(),
                processRuntime: noopProcessRuntime(activateLogicPro: { activation.activate() })
            ),
            desired: true,
            readValue: readValue,
            pollMatched: { _ in false }
        )

        #expect({
            if case .landed(let action) = outcome { return action == "keyboard-mute" }
            return false
        }())
        #expect(key.keyEvents.count == 1)
        // Logic already owns the keyboard (the process double reads frontmost): nothing to activate.
        #expect(activation.calls == 0)
        let v1 = try #require(readValue())
        #expect(v1)
    }

    @Test("synthetic key retry is bounded at three attempts when value never flips")
    func syntheticKeyRetryExhaustsAfterThreeAttempts() {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let activation = ActivationProbe()
        let runtime = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
        )
        let readValue = { boolValue(f, f.mute[0]) }
        let outcome = AccessibilityChannel.runTrackToggleLadder(
            rungs: AccessibilityChannel.trackToggleLadder(
                button: f.mute[0],
                buttonName: "Mute",
                index: 0,
                desired: true,
                readValue: readValue,
                runtime: runtime,
                keyRuntime: key.runtime(),
                processRuntime: noopProcessRuntime(activateLogicPro: { activation.activate() })
            ),
            desired: true,
            readValue: readValue,
            pollMatched: { _ in false }
        )

        #expect({
            if case .exhausted = outcome { return true }
            return false
        }())
        #expect(key.keyEvents.count == 3)
        // Logic already owns the keyboard (the process double reads frontmost): nothing to activate.
        #expect(activation.calls == 0)
    }

    private final class LateTrackValuePublication: @unchecked Sendable {
        let app: AXUIElement
        let button: AXUIElement
        let pressed: () -> Bool
        var value = false

        /// Publishes the press's effect on the first focus read AFTER the press (a gate read).
        /// The toggle also reads focus before it touches anything, and that read
        /// precedes the press, so it must not publish.
        init(app: AXUIElement, button: AXUIElement, pressed: @escaping () -> Bool) {
            self.app = app
            self.button = button
            self.pressed = pressed
        }

        func attributeValue(_ element: AXUIElement, _ attribute: String) -> AnyObject?? {
            if element == app, attribute == kAXFocusedUIElementAttribute as String {
                if pressed() { value = true }
                return nil
            }
            if element == button, attribute == kAXValueAttribute as String {
                return .some(NSNumber(value: value))
            }
            return nil
        }
    }

    @Test("halt barrier: mute value publishes during gates ⇒ no reverse key post, prior press lands")
    func mutePrePostBarrierStopsReverseToggle() async throws {
        let f = makeToggleFixture()
        let late = LateTrackValuePublication(app: f.app, button: f.mute[0], pressed: {
            f.builder.actionCalls.contains {
                $0.elementID == f.builder.elementID(f.mute[0]) && $0.action == kAXPressAction as String
            }
        })
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in late.value.toggle() }
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            attributeValueHandler: { late.attributeValue($0, $1) }
        )

        let result = await channel.execute(
            operation: "track.set_mute", params: ["index": "0", "enabled": "true"]
        )

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        #expect(obj?["action"] as? String == "press")
        #expect(late.value)
        #expect(key.keyEvents.count == 0)
        #expect(key.flaggedKeyEvents.count == 0)
    }

    @Test("halt barrier: arm value publishes during gates ⇒ no reverse chord post, prior press lands")
    func armPrePostBarrierStopsReverseToggle() async throws {
        let f = makeToggleFixture()
        let late = LateTrackValuePublication(app: f.app, button: f.arm[0], pressed: {
            f.builder.actionCalls.contains {
                $0.elementID == f.builder.elementID(f.arm[0]) && $0.action == kAXPressAction as String
            }
        })
        let key = KeyMouseRecorder()
        key.onFlaggedKey = { _, _ in late.value.toggle() }
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            attributeValueHandler: { late.attributeValue($0, $1) }
        )

        let result = await channel.execute(
            operation: "track.set_arm", params: ["index": "0", "enabled": "true"]
        )

        #expect(result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        #expect(obj?["action"] as? String == "press")
        #expect(late.value)
        #expect(key.keyEvents.count == 0)
        #expect(key.flaggedKeyEvents.count == 0)
    }

    // MARK: - #5 nil AXSelected is not proof of "unselected"

    @Test("#5 exclusive-select confirm: a non-target header with nil/unreadable AXSelected ⇒ NOT exclusive (fail closed)")
    func nonTargetNilSelectedIsNotExclusive() {
        // Target (0) selected; header 1 omits AXSelected entirely (nil). We cannot
        // PROVE header 1 is unselected, so exclusivity is unproven → refuse.
        let f = makeToggleFixture(trackCount: 2, selected: [0], nilSelected: [1])
        let logic = f.builder.makeLogicRuntime(
            appElement: f.app, setAttributeHandler: nil, performActionHandler: nil
        )
        let exclusive = AccessibilityChannel.confirmExclusiveSelection(
            index: 0, runtime: logic
        )
        #expect(!exclusive)
    }

    // MARK: - #4 select→key TOCTOU

    /// Marks a second header selected on the Nth AXPress of a watched header —
    /// modelling a concurrent multi-select that appears between the first exclusive
    /// confirm and the atomic re-confirm right before the key post.
    private final class HeaderPressFlip: @unchecked Sendable {
        let builder: FakeAXRuntimeBuilder
        let watch: AXUIElement
        let onNthPress: Int
        let select: AXUIElement
        var presses = 0
        init(builder: FakeAXRuntimeBuilder, watch: AXUIElement, onNthPress: Int, select: AXUIElement) {
            self.builder = builder
            self.watch = watch
            self.onNthPress = onNthPress
            self.select = select
        }
        func handler(_ element: AXUIElement, _ action: String) -> Bool {
            if action == (kAXPressAction as String), element == watch {
                presses += 1
                if presses == onNthPress {
                    builder.setAttribute(select, kAXSelectedAttribute as String, true)
                }
            }
            return true
        }
    }

    @Test("select→key TOCTOU: selection changes during focus read ⇒ final gate refuses, key NOT posted")
    func selectionChangeDuringFocusReadFailsClosed() async throws {
        let f = makeToggleFixture(trackCount: 2, selected: [0])
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
        }
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            attributeValueHandler: { element, attribute in
                if element == f.app, attribute == kAXFocusedUIElementAttribute as String {
                    f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
                }
                return nil
            }
        )

        let result = await channel.execute(
            operation: "track.set_mute", params: ["index": "0", "enabled": "true"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "selection_not_exclusive")
        #expect(!boolValue(f, f.mute[0])!)
        #expect(key.keyEvents.count == 0)
        #expect(key.flaggedKeyEvents.count == 0)
    }

    @Test("focus safe before activation but unsafe after activation refuses the key")
    func focusBecomingUnsafeDuringActivationFailsClosed() async throws {
        let f = makeToggleFixture()
        let textField = f.builder.element(9500)
        f.builder.setAttribute(textField, kAXRoleAttribute as String, kAXTextFieldRole as String)
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
        }
        // Logic is not frontmost at first, so it is activated, and the activation is what moves the
        // focus into a text field. (With Logic already frontmost nothing is activated.)
        let frontmost = FrontmostProbe(falseReads: 1)
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            activateLogicPro: {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, textField)
                return true
            },
            logicIsFrontmost: { frontmost.read() }
        )

        let result = await channel.execute(
            operation: "track.set_mute", params: ["index": "0", "enabled": "true"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect((obj?["error"] as? String)! == "unsafe_focus_for_synthetic_key")
        #expect(key.keyEvents.isEmpty)
        #expect(!boolValue(f, f.mute[0])!)
    }

    @Test("#4 select→key TOCTOU: selection lost between confirm and post ⇒ fail closed, key NOT posted")
    func selectionLostBeforeKeyFailsClosed() async throws {
        let f = makeToggleFixture(trackCount: 2, selected: [0])  // header 1 starts unselected
        let key = KeyMouseRecorder()
        key.onKeyEvent = { code in
            if code == AccessibilityChannel.trackMuteKeyCode {
                f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            }
        }
        // The keyboard rung re-confirms exclusivity IMMEDIATELY before the key. The
        // SECOND confirm's own selectTrackViaAX presses header 0 (press #2 overall),
        // and at that instant header 1 becomes selected too — so the re-check sees a
        // non-exclusive selection and must refuse without posting.
        let flip = HeaderPressFlip(builder: f.builder, watch: f.headers[0], onNthPress: 2, select: f.headers[1])
        let channel = makeChannel(
            f, keyRuntime: key.runtime(),
            performAction: { flip.handler($0, $1) },
            setAttribute: { element, attribute, value in
                // AXPress owns the selection transition that injects this race.
                if attribute == kAXSelectedChildrenAttribute as String || attribute == kAXSelectedAttribute as String {
                    return false
                }
                f.builder.setAttribute(element, attribute, value)
                return true
            }
        )

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "selection_not_exclusive")
        // Load-bearing: the TOCTOU re-check caught the change → key NEVER posted.
        #expect(key.keyEvents.isEmpty)
        #expect(!boolValue(f, f.mute[0])!)  // live force-unwrap (fixture always sets 0/1)
    }

    // MARK: - #6 keyboard-focus gate

    private final class AppRootDropDuringFocusGate: @unchecked Sendable {
        let app: AXUIElement
        var dropDuringFocusGate = false
        var readable = true

        init(app: AXUIElement) {
            self.app = app
        }

        func pid() -> pid_t? {
            readable ? 4242 : nil
        }

        func attributeValue(_ element: AXUIElement, _ attribute: String) -> AnyObject?? {
            if dropDuringFocusGate,
               element == app,
               attribute == kAXWindowsAttribute as String {
                readable = false
            }
            return nil
        }
    }

    @Test("#6 focus gate: unreadable app root ⇒ mute refuses the synthetic key")
    func muteRefusesWhenAppRootIsUnreadable() async throws {
        let f = makeToggleFixture()
        let appRoot = AppRootDropDuringFocusGate(app: f.app)
        let key = KeyMouseRecorder()
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            performAction: { element, _ in
                if element == f.mute[0] { appRoot.dropDuringFocusGate = true }
                return true
            },
            logicProPID: { appRoot.pid() },
            attributeValueHandler: { appRoot.attributeValue($0, $1) }
        )

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj?["focus_guard"] as? String == "app_root_unreadable")
        #expect(key.keyEvents.count + key.flaggedKeyEvents.count == 0)
        #expect(!boolValue(f, f.mute[0])!)
    }

    @Test("#6 focus gate: unreadable app root ⇒ arm refuses the synthetic chord")
    func armRefusesWhenAppRootIsUnreadable() async throws {
        let f = makeToggleFixture()
        let appRoot = AppRootDropDuringFocusGate(app: f.app)
        let key = KeyMouseRecorder()
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            performAction: { element, _ in
                if element == f.arm[0] { appRoot.dropDuringFocusGate = true }
                return true
            },
            logicProPID: { appRoot.pid() },
            attributeValueHandler: { appRoot.attributeValue($0, $1) }
        )

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj?["focus_guard"] as? String == "app_root_unreadable")
        #expect(key.keyEvents.count + key.flaggedKeyEvents.count == 0)
        #expect(!boolValue(f, f.arm[0])!)
    }

    @Test("#6 focus gate: unreadable focused element ⇒ mute refuses the synthetic key")
    func muteRefusesWhenFocusedElementIsUnreadable() async throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            attributeValueHandler: { element, attribute in
                if element == f.app, attribute == kAXFocusedUIElementAttribute as String {
                    return .some(nil)
                }
                return nil
            }
        )

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj?["focus_guard"] as? String == "focus_unreadable")
        #expect(key.keyEvents.count + key.flaggedKeyEvents.count == 0)
        #expect(!boolValue(f, f.mute[0])!)
    }

    @Test("#6 focus gate: unreadable focused element ⇒ arm refuses the synthetic chord")
    func armRefusesWhenFocusedElementIsUnreadable() async throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            attributeValueHandler: { element, attribute in
                if element == f.app, attribute == kAXFocusedUIElementAttribute as String {
                    return .some(nil)
                }
                return nil
            }
        )

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj?["focus_guard"] as? String == "focus_unreadable")
        #expect(key.keyEvents.count + key.flaggedKeyEvents.count == 0)
        #expect(!boolValue(f, f.arm[0])!)
    }

    @Test("#6 focus gate: unreadable focused role refuses the synthetic key")
    func muteRefusesWhenFocusedRoleIsUnreadable() async throws {
        let f = makeToggleFixture()
        let unknown = f.builder.element(9501)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, unknown)
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(
            operation: "track.set_mute", params: ["index": "0", "enabled": "true"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect((obj?["error"] as? String)! == "unsafe_focus_for_synthetic_key")
        #expect((obj?["focus_guard"] as? String)! == "role_unreadable")
        #expect(key.keyEvents.isEmpty)
        #expect(!boolValue(f, f.mute[0])!)
    }

    @Test("#6 focus gate: unreadable window list refuses the synthetic key")
    func muteRefusesWhenWindowListIsUnreadable() async throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
        }
        let channel = makeChannel(
            f,
            keyRuntime: key.runtime(),
            attributeValueHandler: { element, attribute in
                if element == f.app, attribute == kAXWindowsAttribute as String {
                    return .some(nil)
                }
                return nil
            }
        )

        let result = await channel.execute(
            operation: "track.set_mute", params: ["index": "0", "enabled": "true"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect((obj?["error"] as? String)! == "unsafe_focus_for_synthetic_key")
        #expect(key.keyEvents.isEmpty)
        #expect(!boolValue(f, f.mute[0])!)
    }

    @Test("#6 focus gate: a focused editable text field ⇒ mute refuses the synthetic key (unsafe_focus_for_synthetic_key)")
    func muteRefusesWhenFocusIsEditableText() async throws {
        let f = makeToggleFixture()
        // Focus is on a rename/search text field — a synthetic 'm' would type text.
        let textField = f.builder.element(9500)
        f.builder.setAttribute(textField, kAXRoleAttribute as String, kAXTextFieldRole as String)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, textField)
        let key = KeyMouseRecorder()
        key.onKeyEvent = { code in
            if code == AccessibilityChannel.trackMuteKeyCode {
                f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            }
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(key.keyEvents.isEmpty)  // key NEVER posted
        #expect(!boolValue(f, f.mute[0])!)
    }

    @Test("#6 focus gate: a focused editable text field ⇒ arm refuses the synthetic chord")
    func armRefusesWhenFocusIsEditableText() async throws {
        let f = makeToggleFixture()
        let textField = f.builder.element(9500)
        f.builder.setAttribute(textField, kAXRoleAttribute as String, kAXTextFieldRole as String)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, textField)
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(key.flaggedKeyEvents.isEmpty)  // chord NEVER posted
        #expect(!boolValue(f, f.arm[0])!)
    }

    // MARK: - #2 transport unreadable ⇒ arm fails closed (never State A while maybe recording)

    @Test("#2 arm honesty: transport Record UNREADABLE at post-actuate ⇒ transport_state_unknown, not State A")
    func armFailsClosedWhenTransportUnreadable() async throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        guard case let .resolved(armCode, _) = AccessibilityChannel.resolveArmChord() else {
            Issue.record("default arm chord must resolve")
            return
        }
        // Make the control-bar Record checkbox UNREADABLE (a non-numeric AXValue →
        // readControlBarCheckboxValue returns nil), so transport state is unknown.
        f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, "unreadable")
        let key = KeyMouseRecorder()
        // The arm key genuinely flips the record-enable checkbox — but with the
        // transport state unreadable we still cannot honestly claim a clean arm.
        key.onFlaggedKey = { code, _ in
            if code == armCode { f.builder.setAttribute(arm, kAXValueAttribute as String, 1) }
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "transport_state_unknown")
        // The checkbox DID flip, yet arm is NOT claimed as State A (success:false
        // + State C error above prove it was never a verified clean arm).
        #expect(boolValue(f, arm)!)
        #expect(key.mouseEvents.isEmpty)
    }

    @Test("arm honesty: a key that stops active transport recording fails closed, never State A")
    func armFailsClosedWhenKeyStopsRecording() async throws {
        let f = makeToggleFixture()
        f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, 1)
        let armCode = AccessibilityChannel.defaultArmKeyCode
        let key = KeyMouseRecorder()
        key.onFlaggedKey = { code, _ in
            guard code == armCode else { return }
            f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1)
            f.builder.setAttribute(f.recordCheckbox, kAXValueAttribute as String, 0)
        }
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(
            operation: "track.set_arm", params: ["index": "0", "enabled": "true"]
        )

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "readback_mismatch")
        let v1 = try #require(obj?["recording_stopped"] as? Bool)
        #expect(v1)
        #expect(boolValue(f, f.arm[0])!)
        #expect(!boolValue(f, f.recordCheckbox)!)
        #expect(key.keyEvents.count == 0)
        #expect(key.flaggedKeyEvents.count == 1)
    }

    // MARK: - Round 5 item 2: a focused text editor refuses the whole toggle, press rung included

    /// Measured on Logic 13 (7801, ko), on the track rename field and the Mixer strip name field:
    /// with the track rename field or the Mixer strip name field focused (AXTextField, AXValue
    /// settable), `mute` returned State A `keyboard-mute` and the field was gone afterwards. The focus
    /// guard sat only in front of the key rung. This fixture models an actuation that ends the editor
    /// the way Logic did (focus moves to the strip's Input Monitoring checkbox).
    private func focusTextEditorThatAnActuationCloses(
        _ f: ToggleFixture, role: String = kAXTextFieldRole as String
    ) -> (field: AXUIElement, closedTo: AXUIElement) {
        let field = f.builder.element(9600)
        f.builder.setAttribute(field, kAXRoleAttribute as String, role)
        f.builder.setAttribute(field, kAXValueAttribute as String, "오디오 19")
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, field)
        let inputMonitoring = f.builder.element(9601)
        f.builder.setAttribute(inputMonitoring, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        return (field, inputMonitoring)
    }

    @Test("a focused rename field refuses the toggle before any rung actuates and leaves the editor open",
          arguments: ["track.set_mute", "track.set_solo", "track.set_arm"])
    func toggleRefusesBeforeActuatingWhileATextEditorIsFocused(operation: String) async throws {
        let f = makeToggleFixture()
        let (field, closedTo) = focusTextEditorThatAnActuationCloses(f)
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            f.builder.setAttribute(f.solo[0], kAXValueAttribute as String, 1)
        }
        key.onFlaggedKey = { _, _ in f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1) }
        let channel = makeChannel(f, keyRuntime: key.runtime(), performAction: { _, action in
            if action == kAXPressAction as String {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, closedTo)
            }
            return true
        })

        let result = await channel.execute(operation: operation, params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = try #require(object(result.message))
        #expect(obj["state"] as? String == "C")
        #expect(obj["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj["focus_guard"] as? String == kAXTextFieldRole as String)
        #expect(obj["focus_guard_stage"] as? String == "before_actuation")
        // The router must not hand the open editor to MCU or a CGEvent key either.
        #expect(!result.isSuccess && !result.isNotSent)
        #expect(f.builder.actionCalls.isEmpty)
        #expect(key.keyEvents.isEmpty)
        #expect(key.flaggedKeyEvents.isEmpty)
        let focused = try #require(f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String))
        #expect(CFEqual(focused as CFTypeRef, field))
        #expect(!(try #require(boolValue(f, f.mute[0]))))
        #expect(!(try #require(boolValue(f, f.solo[0]))))
        #expect(!(try #require(boolValue(f, f.arm[0]))))
    }

    @Test("a non-text-role element with a settable insertion point is a text editor before actuation too")
    func toggleRefusesAnInsertionPointEditorBeforeActuating() async throws {
        let f = makeToggleFixture()
        let (field, _) = focusTextEditorThatAnActuationCloses(f, role: kAXLayoutItemRole as String)
        f.builder.setAttribute(field, kAXInsertionPointLineNumberAttribute as String, 0)
        f.builder.setAttributeSettable(field, kAXValueAttribute as String, true)
        let channel = makeChannel(f, keyRuntime: KeyMouseRecorder().runtime())

        let result = await channel.execute(operation: "track.set_solo", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = try #require(object(result.message))
        #expect(obj["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj["focus_guard_stage"] as? String == "before_actuation")
        #expect(f.builder.actionCalls.isEmpty)
    }

    @Test("the Logic 13 strip group (insertion point, nothing settable) still lets the press rung run")
    func pressRungStillRunsUnderThePassiveStripGroup() async throws {
        let f = makeToggleFixture()
        let strip = f.builder.element(9700)
        f.builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        f.builder.setAttribute(strip, kAXInsertionPointLineNumberAttribute as String, 0)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, strip)
        let solo = f.solo[0]
        let channel = makeChannel(f, keyRuntime: KeyMouseRecorder().runtime(), performAction: { element, action in
            if action == kAXPressAction as String, CFEqual(element, solo) {
                f.builder.setAttribute(solo, kAXValueAttribute as String, 1)
            }
            return true
        })

        let result = await channel.execute(operation: "track.set_solo", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess)
        let obj = try #require(object(result.message))
        #expect(obj["action"] as? String == "press")
        #expect(try #require(boolValue(f, solo)))
    }

    // MARK: - A focus that does not read refuses the toggle before anything else

    /// Where the focus reading fails, and whether the checkbox already shows the requested value
    /// (the no-op State A branch) or not (the press/key branch).
    enum UnreadableFocusCase: CaseIterable, CustomStringConvertible {
        case appRootAlreadyMatching, appRootChanging
        case focusedElementAlreadyMatching, focusedElementChanging
        case roleAlreadyMatching, roleChanging
        case insertionPointAlreadyMatching, insertionPointChanging

        var checkboxAlreadyMatches: Bool {
            switch self {
            case .appRootAlreadyMatching, .focusedElementAlreadyMatching, .roleAlreadyMatching,
                 .insertionPointAlreadyMatching: return true
            case .appRootChanging, .focusedElementChanging, .roleChanging,
                 .insertionPointChanging: return false
            }
        }

        var expectedGuard: String {
            switch self {
            case .appRootAlreadyMatching, .appRootChanging: return "app_root_unreadable"
            case .focusedElementAlreadyMatching, .focusedElementChanging: return "focus_unreadable"
            case .roleAlreadyMatching, .roleChanging: return "role_unreadable"
            case .insertionPointAlreadyMatching, .insertionPointChanging: return "insertion_point_unreadable"
            }
        }

        var description: String { "\(expectedGuard), already matching: \(checkboxAlreadyMatches)" }
    }

    /// Records every AX attribute read, and fails the focus reading at one stage. Only the FIRST
    /// focus reading fails: a later one reads normally, so code that goes on to look up the header
    /// finds it and can press it, which is what the old code did.
    private final class FirstFocusReadFails: @unchecked Sendable {
        let app: AXUIElement
        let unreadableCase: UnreadableFocusCase
        private let lock = NSLock()
        private var pidCalls = 0
        private var focusReads = 0
        private(set) var reads: [(element: AXUIElement, attribute: String)] = []

        init(app: AXUIElement, unreadableCase: UnreadableFocusCase) {
            self.app = app
            self.unreadableCase = unreadableCase
        }

        func pid() -> pid_t? {
            lock.lock(); defer { lock.unlock() }
            pidCalls += 1
            switch unreadableCase {
            case .appRootAlreadyMatching, .appRootChanging: return pidCalls == 1 ? nil : 4242
            default: return 4242
            }
        }

        func attributeValue(_ element: AXUIElement, _ attribute: String) -> AnyObject?? {
            lock.lock(); defer { lock.unlock() }
            reads.append((element, attribute))
            guard element == app, attribute == kAXFocusedUIElementAttribute as String else { return nil }
            focusReads += 1
            switch unreadableCase {
            case .focusedElementAlreadyMatching, .focusedElementChanging:
                return focusReads == 1 ? .some(nil) : nil
            default:
                return nil
            }
        }
    }

    @Test("a focus that does not read refuses mute, solo and arm before any header lookup, press or key",
          arguments: ["track.set_mute", "track.set_solo", "track.set_arm"], UnreadableFocusCase.allCases)
    func toggleRefusesBeforeAnyLookupWhenTheFocusDoesNotRead(
        operation: String, unreadableCase: UnreadableFocusCase
    ) async throws {
        let f = makeToggleFixture()
        let checkbox = switch operation {
        case "track.set_mute": f.mute[0]
        case "track.set_solo": f.solo[0]
        default: f.arm[0]
        }
        if unreadableCase.checkboxAlreadyMatches {
            f.builder.setAttribute(checkbox, kAXValueAttribute as String, 1)
        }
        // A focused element whose role is not published: the role read fails.
        let roleless = f.builder.element(9800)
        if unreadableCase == .roleAlreadyMatching || unreadableCase == .roleChanging {
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, roleless)
        }
        // A focused element of a non-text role whose insertion point read fails with cannotComplete.
        let insertionFails = unreadableCase == .insertionPointAlreadyMatching
            || unreadableCase == .insertionPointChanging
        if insertionFails {
            f.builder.setAttribute(roleless, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, roleless)
        }
        let probe = FirstFocusReadFails(app: f.app, unreadableCase: unreadableCase)
        let presses = PressRecorder()
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            f.builder.setAttribute(f.solo[0], kAXValueAttribute as String, 1)
        }
        key.onFlaggedKey = { _, _ in f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1) }
        let channel = makeChannel(
            f, keyRuntime: key.runtime(),
            performAction: { element, action in
                presses.record(element, action)
                if action == kAXPressAction as String {
                    f.builder.setAttribute(element, kAXValueAttribute as String, 1)
                }
                return true
            },
            logicProPID: { probe.pid() },
            attributeValueHandler: { probe.attributeValue($0, $1) },
            attributeValueResultHandler: { element, attribute in
                guard insertionFails, CFEqual(element, roleless),
                      attribute == kAXInsertionPointLineNumberAttribute as String else { return nil }
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
        )

        let result = await channel.execute(operation: operation, params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = try #require(object(result.message))
        #expect(obj["state"] as? String == "C")
        #expect(obj["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj["focus_guard"] as? String == unreadableCase.expectedGuard)
        #expect(obj["focus_guard_stage"] as? String == "before_actuation")
        #expect(!result.isSuccess && !result.isNotSent)
        // Zero header lookups: nothing but the application's focused element and the focused
        // element itself was read. The header rail, its rows and their checkboxes were never read.
        let headerSide = [f.headers[0], f.mute[0], f.solo[0], f.arm[0]]
        let foreign = probe.reads.filter { read in
            !(CFEqual(read.element, f.app) && read.attribute == kAXFocusedUIElementAttribute as String)
                && !CFEqual(read.element, roleless)
        }
        #expect(foreign.isEmpty, "reads beyond the focus: \(foreign.map { "\(f.builder.elementID($0.element)).\($0.attribute)" })")
        #expect(!probe.reads.contains { read in headerSide.contains { CFEqual($0, read.element) } })
        // Zero AX actions of any kind, and zero keys.
        #expect(presses.count == 0)
        #expect(key.keyEvents.isEmpty)
        #expect(key.flaggedKeyEvents.isEmpty)
        let after = try #require(boolValue(f, checkbox))
        if unreadableCase.checkboxAlreadyMatches { #expect(after) } else { #expect(!after) }
    }

    @Test("a process that does not read is not taken for an older Logic")
    func anUnreadProcessTakesTheStrictWay() {
        func runtime(_ pid: pid_t?, _ version: String?) -> AXLogicProElements.Runtime {
            AXLogicProElements.Runtime(logicProPID: { pid }, ax: makeToggleFixture().builder.makeAXRuntime(),
                observeHost: { _ in version.map { .init(logicVersion: $0) } })
        }
        #expect(runtime(nil, "13.0.1").usesMixerSelection)
        #expect(runtime(nil, nil).usesMixerSelection)
        #expect(runtime(4242, "13.0.1").usesMixerSelection)
        #expect(!runtime(4242, "12.3").usesMixerSelection)
        #expect(!runtime(4242, nil).usesMixerSelection)
    }

    private final class PressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func record(_ element: AXUIElement, _ action: String) {
            lock.lock(); defer { lock.unlock() }
            calls.append(action)
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls.count }
    }

    @Test("a readable track-group focus still lets mute, solo and arm act after the focus read",
          arguments: ["track.set_mute", "track.set_solo", "track.set_arm"])
    func readableFocusStillActs(operation: String) async throws {
        let f = makeToggleFixture()
        let checkbox = switch operation {
        case "track.set_mute": f.mute[0]
        case "track.set_solo": f.solo[0]
        default: f.arm[0]
        }
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            f.builder.setAttribute(f.solo[0], kAXValueAttribute as String, 1)
        }
        key.onFlaggedKey = { _, _ in f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1) }
        let channel = makeChannel(f, keyRuntime: key.runtime(), performAction: { element, action in
            if action == kAXPressAction as String, CFEqual(element, checkbox) {
                f.builder.setAttribute(element, kAXValueAttribute as String, 1)
            }
            return true
        })

        let result = await channel.execute(operation: operation, params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        #expect(try #require(boolValue(f, checkbox)))
    }

    @Test("an insertion point that reads as unsupported or valueless is an answer of absence, so the toggle still acts",
          arguments: ["track.set_mute", "track.set_solo", "track.set_arm"],
          [AXError.attributeUnsupported, AXError.noValue])
    func absentInsertionPointStillActs(operation: String, status: AXError) async throws {
        let f = makeToggleFixture()
        let checkbox = switch operation {
        case "track.set_mute": f.mute[0]
        case "track.set_solo": f.solo[0]
        default: f.arm[0]
        }
        let focused = f.builder.element(9810)
        f.builder.setAttribute(focused, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, focused)
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in
            f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
            f.builder.setAttribute(f.solo[0], kAXValueAttribute as String, 1)
        }
        key.onFlaggedKey = { _, _ in f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1) }
        let channel = makeChannel(
            f, keyRuntime: key.runtime(),
            performAction: { element, action in
                if action == kAXPressAction as String, CFEqual(element, checkbox) {
                    f.builder.setAttribute(element, kAXValueAttribute as String, 1)
                }
                return true
            },
            attributeValueResultHandler: { element, attribute in
                guard CFEqual(element, focused),
                      attribute == kAXInsertionPointLineNumberAttribute as String else { return nil }
                return .failure(.init(raw: status.rawValue))
            }
        )

        let result = await channel.execute(operation: operation, params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        #expect(try #require(boolValue(f, checkbox)))
    }

    // MARK: - Issue #1604: focus left on a track-name field after a click

    /// What Logic 13 (7801, ko-KR) read after the header name was focused: the focus is an
    /// AXTextField that is the child of the name AXTextField (its AXDescription is the committed
    /// name), selecting the whole name; the name sits in a layout-item row of the header group,
    /// inside scroll and split groups, inside the Tracks group.
    private struct NameClickFocus {
        let field: AXUIElement
        let tracksGroup: AXUIElement
        let headerGroup: AXUIElement
    }

    private func focusTrackNameField(
        _ f: ToggleFixture, typed: String = "오디오 2", committed: String = "오디오 2",
        underHeaderGroupDirectly: Bool = false
    ) -> NameClickFocus {
        let b = f.builder
        let window = b.element(9001)
        let tracksGroup = b.element(9800), split = b.element(9801), headerGroup = b.element(9802)
        let row = b.element(9803), name = b.element(9804), field = b.element(9805)
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        for group in [tracksGroup, headerGroup] { b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String) }
        b.setAttribute(split, kAXRoleAttribute as String, kAXSplitGroupRole as String)
        b.setAttribute(row, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        for text in [name, field] { b.setAttribute(text, kAXRoleAttribute as String, kAXTextFieldRole as String) }
        b.setAttribute(name, kAXDescriptionAttribute as String, committed)
        b.setAttribute(field, kAXValueAttribute as String, typed)
        b.setAttributeSettable(field, kAXValueAttribute as String, true)
        b.setAttributeSettable(field, kAXSelectedTextRangeAttribute as String, true)
        b.setChildren(window, b.makeAXRuntime().children(window) + [tracksGroup])
        b.setChildren(tracksGroup, [split])
        b.setChildren(split, [headerGroup])
        b.setChildren(headerGroup, [row])
        if underHeaderGroupDirectly {
            b.setChildren(headerGroup, [row, field])
        }
        b.setChildren(row, [name])
        b.setChildren(name, underHeaderGroupDirectly ? [] : [field])
        b.setChildren(field, [])
        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, field)
        return NameClickFocus(field: field, tracksGroup: tracksGroup, headerGroup: headerGroup)
    }

    private func focusIs(_ f: ToggleFixture, _ element: AXUIElement) -> Bool {
        guard let focused = f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String) else { return false }
        return CFEqual(focused as CFTypeRef, element)
    }

    @Test(arguments: ["Bass", "Pending"])
    func selectLeavesOnlyAnUnchangedTrackName(_ typed: String) async {
        let f = makeToggleFixture(trackCount: 2, selected: [1])
        let name = focusTrackNameField(f, typed: typed, committed: "Bass")
        let channel = makeChannel(f, keyRuntime: KeyMouseRecorder().runtime(), setAttribute: { element, attribute, value in
            if attribute == kAXFocusedAttribute as String, element == name.tracksGroup {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, element)
            } else if attribute == kAXSelectedChildrenAttribute as String, let rows = value as? [AXUIElement] {
                for header in f.headers {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, rows.contains { CFEqual(header, $0) })
                }
            } else { return false }
            return true
        })
        let result = await channel.execute(operation: "track.select", params: ["index": "0"])
        let unchanged = typed == "Bass"
        #expect(object(result.message)?["state"] as? String == (unchanged ? "A" : "C"))
        #expect(selectedRows(f) == (unchanged ? [0] : [1]))
        #expect(focusIs(f, unchanged ? name.tracksGroup : name.field))
    }

    @Test("after a name click, the toggle moves focus to the Tracks group, verifies it, then posts the key",
          arguments: [
            ("track.set_mute", "keyboard-mute"), ("track.set_solo", "keyboard-solo"),
          ])
    func toggleLeavesAnUnchangedNameFieldThenPostsTheKey(operation: String, action: String) async throws {
        let f = makeToggleFixture()
        let name = focusTrackNameField(f)
        let key = KeyMouseRecorder()
        let control = operation == "track.set_mute" ? f.mute[0] : f.solo[0]
        var focusAtPost: AXUIElement?
        key.onKeyEvent = { _ in
            focusAtPost = (f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String) as AnyObject?)
                .map { $0 as! AXUIElement }
            f.builder.setAttribute(control, kAXValueAttribute as String, 1)
        }
        let channel = makeChannel(f, keyRuntime: key.runtime(), setAttribute: { element, attribute, _ in
            if attribute == kAXFocusedAttribute as String, element == name.tracksGroup {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, name.tracksGroup)
            }
            return true
        })

        let result = await channel.execute(operation: operation, params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        let obj = try #require(object(result.message))
        #expect(obj["state"] as? String == "A")
        #expect(obj["action"] as? String == action)
        #expect(try #require(boolValue(f, control)))
        #expect(key.keyEvents.count == 1)
        let at = try #require(focusAtPost)
        #expect(CFEqual(at, name.tracksGroup))
        #expect(key.mouseEvents.isEmpty)
    }

    @Test("after a name click, arm leaves the unchanged name field and only then posts its chord")
    func armLeavesAnUnchangedNameFieldThenPostsTheChord() async throws {
        let f = makeToggleFixture()
        let name = focusTrackNameField(f)
        let key = KeyMouseRecorder()
        var focusAtPost: AXUIElement?
        key.onFlaggedKey = { _, _ in
            focusAtPost = (f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String) as AnyObject?)
                .map { $0 as! AXUIElement }
            f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1)
        }
        let channel = makeChannel(f, keyRuntime: key.runtime(), setAttribute: { element, attribute, _ in
            if attribute == kAXFocusedAttribute as String, element == name.tracksGroup {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, name.tracksGroup)
            }
            return true
        })

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        #expect(try #require(boolValue(f, f.arm[0])))
        #expect(key.flaggedKeyEvents.count == 1)
        #expect(key.keyEvents.isEmpty)
        #expect(CFEqual(try #require(focusAtPost), name.tracksGroup))
    }

    @Test("a name field with pending text is never left: refused, focus untouched, no key",
          arguments: ["track.set_mute", "track.set_solo", "track.set_arm"])
    func toggleKeepsAPendingNameEditor(operation: String) async throws {
        let f = makeToggleFixture()
        let name = focusTrackNameField(f, typed: "Pending1604")
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: operation, params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = try #require(object(result.message))
        #expect(obj["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(obj["focus_guard_stage"] as? String == "before_actuation")
        #expect(f.builder.setCalls.isEmpty)
        #expect(f.builder.actionCalls.isEmpty)
        #expect(key.keyEvents.isEmpty && key.flaggedKeyEvents.isEmpty)
        #expect(focusIs(f, name.field))
    }

    @Test("an editor outside the name-field shape (rename menu) is never left")
    func toggleKeepsARenameMenuEditor() async throws {
        let f = makeToggleFixture()
        let name = focusTrackNameField(f, underHeaderGroupDirectly: true)
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: key.runtime())

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        #expect(f.builder.setCalls.isEmpty)
        #expect(key.keyEvents.isEmpty)
        #expect(focusIs(f, name.field))
    }

    @Test("when focus does not land on the Tracks group the toggle refuses and posts no key")
    func toggleRefusesWhenTheFocusMoveDoesNotLand() async throws {
        let f = makeToggleFixture()
        _ = focusTrackNameField(f)
        let key = KeyMouseRecorder()
        // The write reports success and Logic keeps the editor focused.
        let channel = makeChannel(f, keyRuntime: key.runtime(), setAttribute: { _, _, _ in true })

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = try #require(object(result.message))
        #expect(obj["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(key.keyEvents.isEmpty)
        #expect(f.builder.actionCalls.isEmpty)
    }

    // MARK: - #2069: the focus in the Browser's search field after a project opens

    /// The Library's search field in the ko-KR census of 2026-09-21: an AXTextField with subrole AXSearchField and
    /// an empty AXValue, beside the Tracks area (a group holding the scroll area of the Tracks contents).
    /// Without `subrole` it is any other text field.
    private func focusSearchField(
        _ f: ToggleFixture, value: String = "", subrole: String? = kAXSearchFieldSubrole as String
    ) -> (field: AXUIElement, tracksArea: AXUIElement) {
        let b = f.builder
        let window = b.element(9001)
        let browser = b.element(9820), field = b.element(9821)
        let tracksArea = b.element(9822), scroll = b.element(9823), content = b.element(9824)
        for group in [browser, tracksArea, content] { b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String) }
        b.setAttribute(scroll, kAXRoleAttribute as String, kAXScrollAreaRole as String)
        b.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
        b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
        if let subrole { b.setAttribute(field, kAXSubroleAttribute as String, subrole) }
        b.setAttribute(field, kAXValueAttribute as String, value)
        b.setAttributeSettable(field, kAXValueAttribute as String, true)
        b.setChildren(window, b.makeAXRuntime().children(window) + [browser, tracksArea])
        b.setChildren(browser, [field])
        b.setChildren(field, [])
        b.setChildren(tracksArea, [scroll])
        b.setChildren(scroll, [content])
        b.setChildren(content, [])
        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, field)
        return (field, tracksArea)
    }

    @Test("select leaves an empty search field for the Tracks area; text in it or another field is refused",
          arguments: [("", true), ("k", true), ("", false)])
    func selectLeavesOnlyAnEmptySearchField(_ typed: String, _ search: Bool) async {
        let f = makeToggleFixture(trackCount: 2, selected: [1])
        let focus = focusSearchField(f, value: typed, subrole: search ? kAXSearchFieldSubrole as String : nil)
        let channel = makeChannel(f, keyRuntime: KeyMouseRecorder().runtime(), setAttribute: { element, attribute, value in
            if attribute == kAXFocusedAttribute as String, element == focus.tracksArea {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, element)
            } else if attribute == kAXSelectedChildrenAttribute as String, let rows = value as? [AXUIElement] {
                for header in f.headers {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, rows.contains { CFEqual(header, $0) })
                }
            } else { return false }
            return true
        })
        let result = await channel.execute(operation: "track.select", params: ["index": "0"])
        let left = typed.isEmpty && search
        #expect(object(result.message)?["state"] as? String == (left ? "A" : "C"), "\(result.message)")
        #expect(selectedRows(f) == (left ? [0] : [1]))
        #expect(focusIs(f, left ? focus.tracksArea : focus.field))
    }

    @Test("the search field is left only when the Tracks area reads as focused afterwards")
    func selectRefusesWhenTheTracksAreaDoesNotTakeTheFocus() async {
        let f = makeToggleFixture(trackCount: 2, selected: [1])
        let focus = focusSearchField(f)
        // The write reports success and Logic keeps the search field focused.
        let channel = makeChannel(f, keyRuntime: KeyMouseRecorder().runtime(), setAttribute: { _, _, _ in true })
        let result = await channel.execute(operation: "track.select", params: ["index": "0"])
        #expect(object(result.message)?["error"] as? String == "unsafe_focus_for_synthetic_key", "\(result.message)")
        #expect(selectedRows(f) == [1])
        #expect(focusIs(f, focus.field))
    }

    @Test("a focus that is back in the empty search field before the key stops the key")
    func toggleKeyRefusesWhenTheFocusReturnsToTheSearchField() async throws {
        let f = makeToggleFixture()
        let focus = focusSearchField(f)
        let key = KeyMouseRecorder()
        final class Seen: @unchecked Sendable { var left = false, pressed = false }
        let seen = Seen()
        // The press does not flip the checkbox, and when it returns the focus is in the search field again.
        let channel = makeChannel(f, keyRuntime: key.runtime(), performAction: { element, action in
            if action == kAXPressAction as String, element == f.mute[0], seen.left {
                seen.pressed = true
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, focus.field)
            }
            return true
        }, setAttribute: { element, attribute, _ in
            if attribute == kAXFocusedAttribute as String, element == focus.tracksArea {
                seen.left = true
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, focus.tracksArea)
            }
            return true
        })

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess, "\(result.message)")
        #expect(seen.pressed, "\(result.message)")
        #expect(key.keyEvents.isEmpty && key.flaggedKeyEvents.isEmpty)
        #expect(focusIs(f, focus.field))
    }

    // MARK: - Focus waits are polls, not sleeps

    private final class SleepLog: @unchecked Sendable {
        var calls: [useconds_t] = []
        var onSleep: ((Int) -> Void)?
        var total: Int { calls.reduce(0) { $0 + Int($1) } }
        func sleep(_ micros: useconds_t) {
            calls.append(micros)
            onSleep?(calls.count)
        }
    }

    /// A fixture whose app answers an AXFocusedWindow, so the key window reads as present.
    private func makeKeyWindowFixture(withWindow: Bool = true) -> (ToggleFixture, AXUIElement, AXLogicProElements.Runtime) {
        let f = makeToggleFixture()
        let window = f.builder.element(9500)
        if withWindow { f.builder.setAttribute(f.app, kAXFocusedWindowAttribute as String, window) }
        let logic = f.builder.makeLogicRuntime(appElement: f.app, setAttributeHandler: nil, performActionHandler: nil)
        return (f, window, logic)
    }

    @Test("key-window wait exits after two reads when the window and focus already hold")
    func keyWindowWaitExitsEarlyWhenConditionAlreadyHolds() {
        let (_, _, logic) = makeKeyWindowFixture()
        let log = SleepLog()
        let ready = AccessibilityChannel.awaitLogicKeyWindowReady(
            runtime: logic, processRuntime: noopProcessRuntime(), sleepMicros: log.sleep)
        #expect(ready)
        #expect(log.calls == [AccessibilityChannel.logicFrontmostPollIntervalMicros])
    }

    @Test("key-window wait keeps polling until the window appears, within the old bound")
    func keyWindowWaitWaitsUntilConditionHolds() {
        let (f, window, logic) = makeKeyWindowFixture(withWindow: false)
        let log = SleepLog()
        log.onSleep = { n in
            if n == 3 { f.builder.setAttribute(f.app, kAXFocusedWindowAttribute as String, window) }
        }
        let ready = AccessibilityChannel.awaitLogicKeyWindowReady(
            runtime: logic, processRuntime: noopProcessRuntime(), sleepMicros: log.sleep)
        #expect(ready)
        #expect(log.calls.count == 4)
        #expect(log.total < Int(AccessibilityChannel.logicKeyWindowSettleMicros))
    }

    @Test("key-window wait spends exactly the old 800 ms and reports not-ready when the window never comes")
    func keyWindowWaitIsBoundedByTheOldSettle() {
        let (_, _, logic) = makeKeyWindowFixture(withWindow: false)
        let log = SleepLog()
        let ready = AccessibilityChannel.awaitLogicKeyWindowReady(
            runtime: logic, processRuntime: noopProcessRuntime(), sleepMicros: log.sleep)
        #expect(!ready)
        #expect(log.total == Int(AccessibilityChannel.logicKeyWindowSettleMicros))
    }

    @Test("key-window wait is never satisfied by a focused text field")
    func keyWindowWaitRefusesATextFieldFocus() {
        let (f, _, logic) = makeKeyWindowFixture()
        let field = f.builder.element(9501)
        f.builder.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, field)
        let log = SleepLog()
        let ready = AccessibilityChannel.awaitLogicKeyWindowReady(
            runtime: logic, processRuntime: noopProcessRuntime(), sleepMicros: log.sleep)
        #expect(!ready)
        #expect(log.total == Int(AccessibilityChannel.logicKeyWindowSettleMicros))
    }

    @Test("frontmost + key-window gate costs two poll steps when Logic is already ready")
    func exclusiveSelectionGateIsCheapWhenAlreadyFrontmost() {
        let (_, _, logic) = makeKeyWindowFixture()
        let log = SleepLog()
        let refusal = AccessibilityChannel.confirmExclusiveSelectionRefusal(
            index: 0, runtime: logic, processRuntime: noopProcessRuntime(), sleepMicros: log.sleep)
        #expect(refusal == nil)
        #expect(log.total <= 3 * Int(AccessibilityChannel.logicFrontmostPollIntervalMicros))
    }

    @Test("frontmost gate waits through not-frontmost reads and then proceeds")
    func exclusiveSelectionGateWaitsForFrontmost() {
        let (_, _, logic) = makeKeyWindowFixture()
        let frontmost = FrontmostProbe(falseReads: 5)
        let log = SleepLog()
        let refusal = AccessibilityChannel.confirmExclusiveSelectionRefusal(
            index: 0, runtime: logic,
            processRuntime: noopProcessRuntime(logicIsFrontmost: { frontmost.read() }),
            sleepMicros: log.sleep)
        #expect(refusal == nil)
        #expect(log.calls.count >= 6)
    }

    @Test("frontmost gate refuses logic_not_frontmost after the old two-second bound, never earlier")
    func exclusiveSelectionGateRefusesAtTheOldBound() {
        let (_, _, logic) = makeKeyWindowFixture()
        let log = SleepLog()
        let refusal = AccessibilityChannel.confirmExclusiveSelectionRefusal(
            index: 0, runtime: logic,
            processRuntime: noopProcessRuntime(logicIsFrontmost: { false }), sleepMicros: log.sleep)
        #expect(refusal?.error == .logicNotFrontmost)
        #expect(log.total == Int(AccessibilityChannel.logicFrontmostStabilityTimeoutMicros))
    }

    @Test("frontmost gate is bounded when Logic is frontmost only briefly and keeps losing the front")
    func exclusiveSelectionGateCeilingCoversTheKeyWindowWait() {
        // FOCUS-01: Logic is in front for 20 ms of every 820 ms. Each short front starts the
        // key-window wait, and that wait used to run its full 800 ms outside the two-second
        // ceiling, cycle after cycle (82 s of sleeps). The wait is still given its full 800 ms,
        // but its sleeps count against the ceiling: the worst case is the ceiling plus one last
        // full wait. The time is the sum of the sleeps.
        let (_, _, logic) = makeKeyWindowFixture()
        let log = SleepLog()
        let refusal = AccessibilityChannel.confirmExclusiveSelectionRefusal(
            index: 0, runtime: logic,
            processRuntime: noopProcessRuntime(logicIsFrontmost: { log.total % 820_000 < 20_000 }),
            sleepMicros: log.sleep)
        #expect(refusal?.error == .logicNotFrontmost)
        let worstCase = Int(AccessibilityChannel.logicFrontmostStabilityTimeoutMicros
            + AccessibilityChannel.logicKeyWindowSettleMicros)
        #expect(log.total <= worstCase)
        #expect(log.total >= Int(AccessibilityChannel.logicFrontmostStabilityTimeoutMicros))
    }

    @Test("a key window that appears just after the two-second ceiling is still seen before the gate grants permission")
    func exclusiveSelectionGateWaitsOutTheKeyWindowAfterTheCeiling() {
        // FOCUS-02: Logic reads frontmost from 1.9 s, and its key window becomes readable at
        // 2.2 s. The key-window wait keeps its own full 800 ms bound, so readiness is observed
        // (the poll returned true) before permission is given, not cut off at the 2 s ceiling.
        let (f, window, logic) = makeKeyWindowFixture(withWindow: false)
        let log = SleepLog()
        log.onSleep = { _ in
            if log.total >= 2_200_000 {
                f.builder.setAttribute(f.app, kAXFocusedWindowAttribute as String, window)
            }
        }
        let refusal = AccessibilityChannel.confirmExclusiveSelectionRefusal(
            index: 0, runtime: logic,
            processRuntime: noopProcessRuntime(logicIsFrontmost: { log.total >= 1_900_000 }),
            sleepMicros: log.sleep)
        #expect(refusal == nil)
        #expect(log.total >= 2_200_000, "permission was given at \(log.total) us, before the key window was readable")
    }

    @Test("awaitLogicFrontmost exits at once when already frontmost, waits when not, and gives up at the bound")
    func selectFrontmostWaitContract() async {
        let already = await AccessibilityChannel.awaitLogicFrontmost(
            processRuntime: noopProcessRuntime(), bound: .milliseconds(150), step: .milliseconds(10))
        #expect(already)
        let late = FrontmostProbe(falseReads: 4)
        let eventually = await AccessibilityChannel.awaitLogicFrontmost(
            processRuntime: noopProcessRuntime(logicIsFrontmost: { late.read() }),
            bound: .milliseconds(150), step: .milliseconds(10))
        #expect(eventually)
        #expect(late.checks == 6)
        let never = await AccessibilityChannel.awaitLogicFrontmost(
            processRuntime: noopProcessRuntime(logicIsFrontmost: { false }),
            bound: .milliseconds(30), step: .milliseconds(10))
        #expect(!never)
    }
}

// MARK: - Key commands under a non-ASCII input source (2026-12-08)

extension CoordFreeTrackToggleTests {
    /// The recorder's runtime with `tis` as the input source its plain-letter keys go through.
    private func keyRuntime(_ key: KeyMouseRecorder, tis: FakeKeyCommandTIS) -> AXMouseHelper.Runtime {
        let base = key.runtime()
        return AXMouseHelper.Runtime(
            postMouseEvent: base.postMouseEvent,
            postKeyEvent: base.postKeyEvent,
            postUnicodeScalar: base.postUnicodeScalar,
            sleepMicros: base.sleepMicros,
            postFlaggedKeyEvent: base.postFlaggedKeyEvent,
            prepareMouseClick: base.prepareMouseClick,
            inputSource: tis.inputSource()
        )
    }

    /// Measured 2026-12-08 on Logic 13.0 (7801): under 2-Set Korean the 'm' and 's' keys did
    /// nothing. The fake applies the key only when it reaches Logic under an ASCII-capable layout.
    @Test("mute and solo under 2-Set Korean: the key goes out under ABC, lands, and 2-Set Korean is restored",
          arguments: ["Mute", "Solo"])
    func plainLetterKeyIsPostedUnderABC(_ button: String) async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        let key = KeyMouseRecorder()
        let target = button == "Mute" ? f.mute[0] : f.solo[0]
        let code = button == "Mute" ? AccessibilityChannel.trackMuteKeyCode : AccessibilityChannel.trackSoloKeyCode
        var sourcesAtPost: [String?] = []
        key.onKeyEvent = { posted in
            sourcesAtPost.append(tis.current)
            if posted == code, tis.current == FakeKeyCommandTIS.abc {
                f.builder.setAttribute(target, kAXValueAttribute as String, 1)
            }
        }
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))
        let op = button == "Mute" ? "track.set_mute" : "track.set_solo"

        let result = await channel.execute(operation: op, params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "A")
        #expect(obj?["action"] as? String == "keyboard-\(button.lowercased())")
        #expect(sourcesAtPost == [FakeKeyCommandTIS.abc])
        #expect(tis.current == FakeKeyCommandTIS.korean)
        #expect(tis.selects.last == "select:\(FakeKeyCommandTIS.korean)")
    }

    /// External report (Logic 13.0.1, PostEvent denied): mute and solo posted keys macOS discarded
    /// and timed out. Without PostEvent the key rung refuses before selecting or posting anything.
    @Test("mute and solo without PostEvent: State C post_event_denied, nothing selected or posted",
          arguments: ["Mute", "Solo"])
    func keyRungRefusesWithoutPostEvent(_ button: String) async throws {
        let f = makeToggleFixture()
        let key = KeyMouseRecorder()
        var posted = 0
        key.onKeyEvent = { _ in posted += 1 }
        let base = key.runtime()
        let denied = AXMouseHelper.Runtime(
            postMouseEvent: base.postMouseEvent, postKeyEvent: base.postKeyEvent,
            postUnicodeScalar: base.postUnicodeScalar, sleepMicros: base.sleepMicros,
            postFlaggedKeyEvent: base.postFlaggedKeyEvent, prepareMouseClick: base.prepareMouseClick,
            inputSource: base.inputSource, canPost: { false })
        let channel = makeChannel(f, keyRuntime: denied)
        let op = button == "Mute" ? "track.set_mute" : "track.set_solo"

        let result = await channel.execute(operation: op, params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        let obj = object(result.message)
        #expect(obj?["state"] as? String == "C")
        #expect(obj?["error"] as? String == "post_event_denied")
        #expect(!(try #require(obj?["write_attempted"] as? Bool)))
        #expect(posted == 0)
    }

    /// Measured 2026-12-08: the arm chord Control-Shift-E was not observed under 2-Set Korean.
    @Test("arm under 2-Set Korean: the Control chord goes out under ABC, lands, and 2-Set Korean is restored")
    func armChordIsPostedUnderABC() async throws {
        let f = makeToggleFixture()
        let armCode = AccessibilityChannel.defaultArmKeyCode
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        let key = KeyMouseRecorder()
        var sourcesAtPost: [String?] = []
        key.onFlaggedKey = { code, _ in
            sourcesAtPost.append(tis.current)
            if code == armCode, tis.current == FakeKeyCommandTIS.abc {
                f.builder.setAttribute(f.arm[0], kAXValueAttribute as String, 1)
            }
        }
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_arm", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        #expect(object(result.message)?["action"] as? String == "keyboard-arm")
        #expect(sourcesAtPost == [FakeKeyCommandTIS.abc])
        #expect(tis.current == FakeKeyCommandTIS.korean)
    }

    @Test("mute under ABC selects nothing")
    func plainLetterUnderABCIsNoOp() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.abc)
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        #expect(tis.selects.isEmpty)
        #expect(tis.current == FakeKeyCommandTIS.abc)
    }

    @Test("no ASCII-capable layout: no key is posted and the refusal names the source")
    func refusalNamesTheSource() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        tis.offeredLayout = nil
        tis.selectable = [FakeKeyCommandTIS.korean]
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        #expect(!key.keyEvents.contains(AccessibilityChannel.trackMuteKeyCode))
        let obj = try #require(object(result.message))
        #expect(obj["state"] as? String == "C")
        #expect(obj["input_source_id"] as? String == FakeKeyCommandTIS.korean)
        let hint = try #require(obj["hint"] as? String)
        #expect(hint.contains(FakeKeyCommandTIS.korean))
        #expect(tis.current == FakeKeyCommandTIS.korean)
    }

    @Test("a key that is never observed names the active input source in the error")
    func exhaustedErrorNamesTheSource() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        let key = KeyMouseRecorder() // never flips
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        let obj = try #require(object(result.message))
        #expect(obj["error"] as? String == "ax_write_failed")
        #expect(obj["input_source_id"] as? String == FakeKeyCommandTIS.korean)
        let switched = try #require(obj["input_source_switched"] as? Bool)
        #expect(switched)
        let hint = try #require(obj["hint"] as? String)
        #expect(hint.contains("Key command not observed"))
        #expect(hint.contains("active input source \(FakeKeyCommandTIS.korean)"))
        #expect(tis.current == FakeKeyCommandTIS.korean)
    }

    // MARK: Review round 1 (IME-01, IME-02, IME-03)

    @Test("IME-01: focus moving into a text field during the layout wait posts no key")
    func focusMovedDuringWaitPostsNothing() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        let textField = f.builder.element(9500)
        f.builder.setAttribute(textField, kAXRoleAttribute as String, kAXTextFieldRole as String)
        var moved = false
        tis.onSettle = {
            guard !moved else { return }
            moved = true
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, textField)
        }
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        #expect(key.keyEvents.isEmpty)
        #expect(object(result.message)?["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(tis.current == FakeKeyCommandTIS.korean)
    }

    @Test("IME-01: a read-back that arrives during the next attempt's wait toggles exactly once")
    func lateReadbackDuringWaitTogglesOnce() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        var settles = 0
        // Waits: before attempt 1's post, after it, then before attempt 2's post. The first key's
        // toggle publishes in that third wait.
        tis.onSettle = {
            settles += 1
            if settles == 3 { f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        }
        let key = KeyMouseRecorder()
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        #expect(key.keyEvents.filter { $0 == AccessibilityChannel.trackMuteKeyCode }.count == 1)
        let muted = try #require(boolValue(f, f.mute[0]))
        #expect(muted)
        #expect(tis.current == FakeKeyCommandTIS.korean)
    }

    @Test("IME-02: a landed toggle whose restore fails is State A with input_source_restore_failed")
    func landedToggleReportsFailedRestore() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        tis.restoreFails = true
        let key = KeyMouseRecorder()
        key.onKeyEvent = { _ in f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1) }
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(result.isSuccess, "\(result.message)")
        let obj = try #require(object(result.message))
        #expect(obj["state"] as? String == "A")
        let failed = try #require(obj["input_source_restore_failed"] as? Bool)
        #expect(failed)
        #expect(obj["input_source_before"] as? String == FakeKeyCommandTIS.korean)
        #expect(obj["input_source_after"] as? String == FakeKeyCommandTIS.abc)
    }

    @Test("IME-02: an unmatched toggle whose restore fails stops after one key and forbids fallback")
    func unmatchedToggleStopsOnFailedRestore() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        tis.restoreFails = true
        let key = KeyMouseRecorder() // never flips
        let channel = makeChannel(f, keyRuntime: keyRuntime(key, tis: tis))

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(!result.isSuccess)
        #expect(key.keyEvents.count == 1)
        let obj = try #require(object(result.message))
        let failed = try #require(obj["input_source_restore_failed"] as? Bool)
        #expect(failed)
        let unsafe = try #require(obj["fallback_unsafe"] as? Bool)
        #expect(unsafe)
        #expect(obj["input_source_before"] as? String == FakeKeyCommandTIS.korean)
        #expect(!result.isSuccess && !result.isNotSent)
    }

    @Test("IME-03: arm-setup verification sends the chord through the same switch as tracks.arm")
    func armSetupVerifyUnderKoreanIsVerified() throws {
        let f = makeToggleFixture()
        let arm = f.arm[0]
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        let key = KeyMouseRecorder()
        var sources: [String?] = []
        // A Latin binding: the chord toggles record-enable only when it reaches Logic under ABC.
        key.onFlaggedKey = { code, _ in
            sources.append(tis.current)
            guard code == 14, tis.current == FakeKeyCommandTIS.abc else { return }
            let armedNow = (f.builder.attributeValue(arm, kAXValueAttribute as String) as? NSNumber)?.intValue == 1
            f.builder.setAttribute(arm, kAXValueAttribute as String, armedNow ? 0 : 1)
        }
        let (logic, _, proc) = armVerifyRuntimes(f, key: key)
        let result = AccessibilityChannel.armSetupVerify(
            keyCode: 14, modifiers: [.maskControl, .maskShift],
            runtime: logic, keyRuntime: keyRuntime(key, tis: tis), processRuntime: proc
        )
        #expect(result == .verified)
        #expect(!sources.isEmpty)
        #expect(sources.allSatisfy { $0 == FakeKeyCommandTIS.abc })
        #expect(tis.current == FakeKeyCommandTIS.korean)
    }

    @Test("IME-08: a toggle that publishes in the retry gap is landed even when the next source read fails")
    func toggleInRetryGapBeatsAFailedSourceRead() async throws {
        let f = makeToggleFixture()
        let tis = FakeKeyCommandTIS(current: FakeKeyCommandTIS.korean)
        let key = KeyMouseRecorder() // the key itself never flips the value
        let base = keyRuntime(key, tis: tis)
        final class Flag: @unchecked Sendable { var value = false }
        let published = Flag()
        let runtime = AXMouseHelper.Runtime(
            postMouseEvent: base.postMouseEvent,
            postKeyEvent: base.postKeyEvent,
            postUnicodeScalar: base.postUnicodeScalar,
            sleepMicros: { micros in
                // The retry gap after the first key: its toggle publishes, and TIS stops reading.
                if micros == AccessibilityChannel.syntheticKeyRetrySettleMicros, !key.keyEvents.isEmpty, !published.value {
                    published.value = true
                    f.builder.setAttribute(f.mute[0], kAXValueAttribute as String, 1)
                    tis.readFails = true
                }
            },
            postFlaggedKeyEvent: base.postFlaggedKeyEvent,
            prepareMouseClick: base.prepareMouseClick,
            inputSource: base.inputSource
        )
        let channel = makeChannel(f, keyRuntime: runtime)

        let result = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])

        #expect(published.value)
        #expect(result.isSuccess, "\(result.message)")
        #expect(object(result.message)?["state"] as? String == "A")
        #expect(key.keyEvents.count == 1)
    }
}

