@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1694: `plugins.set_bypass_verified` on a strip holding Compressor, Channel EQ, Compressor,
/// Gain — two copies of one plug-in, as in the live acceptance. Values follow the live read
/// (slot bypass toggle is an AXCheckBox read 0/1; slot statuses "ok").
/// A Boolean field as text ("true", "false" or "absent"), so a missing field never passes.
private func flag(_ body: [String: Any], _ key: String) -> String {
    (body[key] as? Bool).map { $0 ? "true" : "false" } ?? "absent"
}

@Suite struct Issue1694InsertBypassTests {
    typealias Reading = AccessibilityChannel.InsertBypassReading

    final class Strip: @unchecked Sendable {
        let elements = (0..<4).map { AXUIElementCreateApplication(pid_t(16_940 + $0)) }
        let controls = (0..<4).map { AXUIElementCreateApplication(pid_t(16_950 + $0)) }
        var names = ["Compressor", "Channel EQ", "Compressor", "Gain"]
        var bypassed = [false, false, false, false]
        var sends: [SendSlotObservation] = []
        var io = ["0|s:AXSlider|s:Volume|-|n:100"]
        var output: AXLogicProElements.OutputSlotReading = .destination("Stereo Out")
        var peerBypassUnread = false
        var presses: [Int] = []
        var onPress: ((Int) -> Void)?

        func read(_ slot: Int) -> Reading? {
            Reading(slotElements: elements,
                    slots: (0..<4).map { .init(index: $0, status: "ok", name: names[$0],
                                               bypassed: peerBypassUnread && $0 == 0 ? nil : bypassed[$0]) },
                    control: slot < 4 ? controls[slot] : nil, value: slot < 4 ? bypassed[slot] : nil,
                    sends: sends, otherControls: io, output: output)
        }
        func press(_ element: AXUIElement) -> Bool {
            guard let index = controls.firstIndex(where: { CFEqual($0, element) }) else { return false }
            presses.append(index)
            if let onPress { onPress(index) } else { bypassed[index].toggle() }
            return true
        }
    }

    private func run(_ strip: Strip, slot: Int = 2, bypassed: Bool) async -> [String: Any] {
        let result = await AccessibilityChannel.insertBypassVerified(
            params: ["slot": String(slot), "bypassed": bypassed ? "true" : "false"],
            read: { strip.read($0) }, press: { strip.press($0) }, transportStopped: { true })
        let text: String
        switch result { case .success(let body), .error(let body), .notSent(let body): text = body }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    }

    private func state(_ body: [String: Any]) -> String? { body["state"] as? String }

    @Test func bypassesAndRestoresOnlySlotThreeAmongTwoCopies() async {
        let strip = Strip()
        let on = await run(strip, bypassed: true)
        #expect(state(on) == "A")
        #expect(flag(on, "bypassed") == "true" && flag(on, "changed") == "true")
        #expect(strip.presses == [2])
        #expect(strip.bypassed == [false, false, true, false])
        let off = await run(strip, bypassed: false)
        #expect(state(off) == "A" && flag(off, "bypassed") == "false")
        #expect(strip.presses == [2, 2] && strip.bypassed == [false, false, false, false])
    }

    @Test func alreadyMatchingIsANoOpWithoutPress() async {
        let strip = Strip(); strip.bypassed[2] = true
        let body = await run(strip, bypassed: true)
        #expect(state(body) == "A" && flag(body, "changed") == "false" && flag(body, "write_attempted") == "false")
        #expect(strip.presses.isEmpty)
    }

    /// #726 class: the press landing on the other copy of the same plug-in must not read as success.
    @Test func pressLandingOnTheOtherCopyIsNotStateA() async {
        let strip = Strip(); strip.onPress = { _ in strip.bypassed[0].toggle() }
        let body = await run(strip, bypassed: true)
        #expect(state(body) == "B")
        #expect(flag(body, "other_slots_sends_and_io_unchanged") == "false")
    }

    /// #1906 P2 live: a mismatch names the strip part that changed alongside the bypass.
    @Test func mismatchNamesTheChangedStripControl() async {
        let strip = Strip()
        strip.onPress = { index in strip.bypassed[index].toggle(); strip.io = ["0|s:AXSlider|s:Volume|-|n:90"] }
        let body = await run(strip, bypassed: true)
        #expect(state(body) == "B")
        let diff = body["strip_differences"] as? [String: Any]
        #expect(diff?["other_controls_before"] as? [String] == ["0|s:AXSlider|s:Volume|-|n:100"])
        #expect(diff?["other_controls_after"] as? [String] == ["0|s:AXSlider|s:Volume|-|n:90"])
        #expect(diff?["slots_changed"] == nil && diff?["sends_changed"] == nil)
    }

    /// #1906 P2 live (LB-40): bypassing Channel EQ flips the strip's EQ thumbnail button; that is
    /// the target's own effect, so it is State A. The same flip with another plug-in is not.
    @Test func channelEQBypassMayFlipTheStripEQButtonOnly() async {
        let strip = Strip()
        strip.io = ["0|s:AXButton|s:EQ|-|s:켬", "0|s:AXSlider|s:Volume|-|n:100"]
        strip.onPress = { index in
            strip.bypassed[index].toggle()
            strip.io[0] = strip.bypassed[index] ? "0|s:AXButton|s:EQ|-|s:끔" : "0|s:AXButton|s:EQ|-|s:켬"
        }
        let on = await run(strip, slot: 1, bypassed: true)
        #expect(state(on) == "A" && flag(on, "bypassed") == "true")
        let off = await run(strip, slot: 1, bypassed: false)
        #expect(state(off) == "A" && flag(off, "bypassed") == "false")
        let other = await run(strip, slot: 3, bypassed: true)
        #expect(state(other) == "B")
        strip.onPress = { index in
            strip.bypassed[index].toggle(); strip.io = ["0|s:AXButton|s:EQ|-|s:끔", "0|s:AXSlider|s:Volume|-|n:90"]
        }
        let both = await run(strip, slot: 1, bypassed: true)
        #expect(state(both) == "B")
    }

    @Test func slotsSwappedBetweenReadsAreRefusedBeforeThePress() async {
        let strip = Strip()
        var reads = 0
        let result = await AccessibilityChannel.insertBypassVerified(
            params: ["slot": "2", "bypassed": "true"],
            read: { slot in
                reads += 1
                // The second read sees the two Compressors' elements in swapped positions: same names.
                guard reads > 1, let r = strip.read(slot) else { return strip.read(slot) }
                var elements = r.slotElements; elements.swapAt(0, 2)
                return Reading(slotElements: elements, slots: r.slots, control: r.control, value: r.value,
                               sends: r.sends, otherControls: r.otherControls, output: r.output)
            },
            press: { strip.press($0) }, transportStopped: { true })
        guard case .error(let text) = result else { Issue.record("expected refusal"); return }
        #expect(text.contains("stale_snapshot"))
        #expect(strip.presses.isEmpty)
    }

    @Test func routingChangeAfterPressIsNotStateA() async {
        let strip = Strip(); strip.onPress = { i in strip.bypassed[i].toggle(); strip.io = ["AXButton|Output|Bus 1|"] }
        #expect(state(await run(strip, bypassed: true)) == "B")
    }

    @Test func emptyUnreadAndBadParamsAreRefusedWithoutPress() async {
        let strip = Strip()
        #expect(state(await run(strip, slot: 7, bypassed: true)) == "C")
        let unread = await AccessibilityChannel.insertBypassVerified(params: ["slot": "2", "bypassed": "true"],
            read: { _ in nil }, press: { strip.press($0) }, transportStopped: { true })
        guard case .error = unread else { Issue.record("expected refusal"); return }
        let bad = await AccessibilityChannel.insertBypassVerified(params: ["slot": "2", "bypassed": "yes"],
            read: { strip.read($0) }, press: { strip.press($0) }, transportStopped: { true })
        guard case .error = bad else { Issue.record("expected refusal"); return }
        #expect(strip.presses.isEmpty)
    }

    @Test func playingTransportIsRefused() async {
        let strip = Strip()
        let result = await AccessibilityChannel.insertBypassVerified(params: ["slot": "2", "bypassed": "true"],
            read: { strip.read($0) }, press: { strip.press($0) }, transportStopped: { false })
        guard case .error = result else { Issue.record("expected refusal"); return }
        #expect(strip.presses.isEmpty)
    }

    @Test func commandIsRegisteredOnThePluginsTool() {
        let spec = OperationRegistry.spec(tool: "logic_plugins", command: "set_bypass_verified")
        #expect(spec?.id == .pluginsSetBypassVerified)
        #expect(spec?.mutability == .mutating)
    }
}

extension Issue1694InsertBypassTests {
    /// A real physical Mixer reference issued from the Issue291 host census, for the registry-wide
    /// route and trace suites that dispatch `set_bypass_verified`.
    static func physicalMixerReference(
        _ fixture: Issue291InputAssignmentTests.Fixture? = nil
    ) async throws -> (reference: String, cache: StateCache, registry: TargetRegistry, runtime: AXLogicProElements.Runtime) {
        let fixture = try fixture ?? Issue291InputAssignmentTests.Fixture()
        let cache = StateCache(), registry = TargetRegistry(), router = ChannelRouter()
        let channel = fixture.f.channel(logicOverride: fixture.runtime)
        await router.register(channel)
        let poller = StatePoller(axChannel: channel, cache: cache,
            runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
        #expect(await poller.refreshNow())
        let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache,
            router: router, targetRegistry: registry, fileReader: .unavailable)
        let rows = try #require(sharedJSONObject(sharedResourceText(resource))?["strips"] as? [[String: Any]])
        var reference: String?
        for candidate in rows.compactMap({ $0["mixer_strip_ref"] as? String }) {
            if let held = await registry.resolve(.init(rawValue: candidate))?.physicalMixerStrip,
               CFEqual(held.strip, fixture.f.strips[0]) { reference = candidate }
        }
        return (try #require(reference), cache, registry, fixture.runtime)
    }
}

extension Issue1694InsertBypassTests {
    /// Measured live in ko: the value after un-bypassing landed after the first readback.
    @Test func lateLandingValueIsReadBackWithoutASecondPress() async {
        let strip = Strip(); strip.bypassed[2] = true
        var pending = false
        strip.onPress = { _ in pending = true }
        var reads = 0
        let result = await AccessibilityChannel.insertBypassVerified(
            params: ["slot": "2", "bypassed": "false"],
            read: { slot in
                reads += 1
                if pending, reads >= 5 { strip.bypassed[2] = false; pending = false }
                return strip.read(slot)
            },
            press: { strip.press($0) }, transportStopped: { true })
        guard case .success(let text) = result else { Issue.record("expected success"); return }
        let body = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
        #expect(body["state"] as? String == "A" && flag(body, "bypassed") == "false")
        #expect(strip.presses == [2])
    }
}

/// Review round 1 (PR #1709), one regression per blocker, each from the reviewer's reproduction.
extension Issue1694InsertBypassTests {
    private func call(_ strip: Strip, read: ((Int) -> Reading?)? = nil, press: ((AXUIElement) -> Bool)? = nil,
                      stopped: (() -> Bool?)? = nil) async -> [String: Any] {
        let result = await AccessibilityChannel.insertBypassVerified(
            params: ["slot": "2", "bypassed": "true"],
            read: read ?? { strip.read($0) }, press: press ?? { strip.press($0) }, transportStopped: stopped ?? { true })
        let text: String
        switch result { case .success(let body), .error(let body), .notSent(let body): text = body }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    }

    /// BYP-01: a strip retired from the live Mixer that still answers AX is neither read nor pressed.
    @Test func byp01RetiredStripIsRefusedWithZeroPresses() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let held = try await Self.physicalMixerReference(fx)
        let binding = try #require(await held.registry.resolve(.init(rawValue: held.reference))?.physicalMixerStrip)
        #expect(binding.currentIndex(runtime: fx.runtime) != nil)   // control: live before retirement
        fx.f.reorder([1])
        #expect(binding.currentIndex(runtime: fx.runtime) == nil)
        var presses = 0
        let result = await AXMixerStripBinding.$current.withValue(binding) {
            await AccessibilityChannel.insertBypassVerified(params: ["slot": "0", "bypassed": "true"],
                runtime: fx.runtime, press: { _ in presses += 1; return true }, transportStopped: { true })
        }
        guard case .error(let text) = result else { Issue.record("expected State C"); return }
        #expect(text.contains("readback_unavailable"))
        #expect(presses == 0)
    }

    /// BYP-02: a strip child whose children do not read is refused rather than skipped, so later
    /// slots cannot be renumbered onto it.
    @Test func byp02UnreadableGroupRefusesTheWholeReading() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let held = try await Self.physicalMixerReference(fx)
        let binding = try #require(await held.registry.resolve(.init(rawValue: held.reference))?.physicalMixerStrip)
        let readable = AXMixerStripBinding.$current.withValue(binding) {
            AccessibilityChannel.readInsertBypass(slot: 0, runtime: fx.f.logic)
        }
        #expect(readable != nil)   // control: the same strip reads without the hidden group
        let hidden = fx.f.b.element(1_694_001)
        fx.f.b.setAttribute(hidden, kAXRoleAttribute as String, kAXGroupRole as String)
        let children = fx.f.b.makeAXRuntime().children(binding.strip)
        fx.f.b.setChildren(binding.strip, [hidden] + children)
        fx.f.childrenReadResult = { element in CFEqual(element, hidden) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil }
        let refused = AXMixerStripBinding.$current.withValue(binding) {
            AccessibilityChannel.readInsertBypass(slot: 0, runtime: fx.f.logic)
        }
        #expect(refused == nil)
    }

    /// BYP-02 / IBV-01: an insert row whose bypass toggle is hidden and whose Open label is only in
    /// AXTitle is unresolved, so the whole reading is refused and nothing is pressed.
    @Test func byp02TitleOnlyHiddenRowRefusesWithZeroPresses() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let held = try await Self.physicalMixerReference(fx)
        let binding = try #require(await held.registry.resolve(.init(rawValue: held.reference))?.physicalMixerStrip)
        let row = fx.f.b.element(1_694_010), open = fx.f.b.element(1_694_011)
        fx.f.b.setAttribute(row, kAXRoleAttribute as String, kAXGroupRole as String)
        fx.f.b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        fx.f.b.setAttribute(open, kAXTitleAttribute as String, "open")
        fx.f.b.setChildren(row, [open])
        let children = fx.f.b.makeAXRuntime().children(binding.strip)
        fx.f.b.setChildren(binding.strip, [row] + children)
        let refused = AXMixerStripBinding.$current.withValue(binding) {
            AccessibilityChannel.readInsertBypass(slot: 0, runtime: fx.f.logic)
        }
        #expect(refused == nil)
        var presses = 0
        let result = await AXMixerStripBinding.$current.withValue(binding) {
            await AccessibilityChannel.insertBypassVerified(params: ["slot": "0", "bypassed": "true"],
                runtime: fx.f.logic, press: { _ in presses += 1; return true }, transportStopped: { true })
        }
        guard case .error = result else { Issue.record("expected State C"); return }
        #expect(presses == 0)
    }

    /// IBV-01: an assigned send group carries a bypass toggle and a list button like an insert row,
    /// but the send census identifies it, so it does not make the strip unresolved.
    @Test func ibv01AssignedSendGroupIsIdentifiedNotUnresolved() {
        let b = FakeAXRuntimeBuilder()
        let send = b.element(1_694_020), bypass = b.element(1_694_021), list = b.element(1_694_022)
        b.setAttribute(send, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(bypass, kAXDescriptionAttribute as String, "bypass")
        b.setAttribute(list, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(list, kAXDescriptionAttribute as String, "list")
        b.setChildren(send, [bypass, list])
        let runtime = b.makeAXRuntime()
        #expect(!AccessibilityChannel.hasUnresolvedInsertRow(children: [send], inserts: [], sendGroups: [send], runtime: runtime))
        #expect(AccessibilityChannel.hasUnresolvedInsertRow(children: [send], inserts: [], sendGroups: [], runtime: runtime))
    }

    /// The automation-mode group carries a list menu (ko "목록") and no open or bypass control: it is
    /// not an insert row, so it neither refuses the reading nor shifts the slots.
    @Test func automationModeGroupWithListMenuOnlyIsNotAnInsertRow() {
        let b = FakeAXRuntimeBuilder()
        let group = b.element(1_694_030), menu = b.element(1_694_031)
        b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(menu, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(menu, kAXDescriptionAttribute as String, "목록")
        b.setChildren(group, [menu])
        let runtime = b.makeAXRuntime()
        #expect(!AccessibilityChannel.hasUnresolvedInsertRow(children: [group], inserts: [], sendGroups: [], runtime: runtime))
        #expect(AXLogicProElements.audioPluginInsertSlots(children: [group], runtime: runtime).isEmpty)
    }

    /// IBV-02: a timeout that wins during the final transport read forbids the press.
    @Test func ibv02DeadlineWinningBeforeThePressMeansZeroPresses() async {
        final class Race: @unchecked Sendable { var timedOut = false }
        let strip = Strip(), race = Race()
        var transportReads = 0
        let context = OperationTraceContext(claimDeadlineEffect: { _ in !race.timedOut })
        let body = await OperationTraceContext.$current.withValue(context) {
            await call(strip, stopped: { transportReads += 1; if transportReads == 2 { race.timedOut = true }; return true })
        }
        #expect(transportReads == 2)
        #expect(state(body) == "C")
        #expect(flag(body, "write_attempted") == "false")
        #expect(strip.presses.isEmpty)
    }

    /// IBV-03: a peer that changes between the after-read and its confirmation is not State A.
    @Test func ibv03PeerChangingAfterTheTargetSampleIsStateB() async {
        let strip = Strip()
        var reads = 0
        let body = await call(strip, read: { slot in
            reads += 1
            if reads == 4 { strip.bypassed[0] = true }
            return strip.read(slot)
        })
        #expect(state(body) == "B")
        #expect(flag(body, "other_slots_sends_and_io_unchanged") == "false")
        #expect(strip.presses == [2])
    }

    /// BYP-R01: an unread peer bypass does not turn a verified no-op on the target into State C.
    @Test func r01UnreadPeerKeepsTheVerifiedNoOp() async {
        let strip = Strip(); strip.peerBypassUnread = true; strip.bypassed[2] = true
        let body = await run(strip, bypassed: true)
        #expect(state(body) == "A" && flag(body, "changed") == "false" && flag(body, "write_attempted") == "false")
        #expect(strip.presses.isEmpty)
    }

    /// BYP-03: a failed press is not credited with another writer's change.
    @Test func byp03FailedPressIsNotStateAEvenIfTheValueLands() async {
        let strip = Strip()
        let body = await call(strip, press: { _ in strip.bypassed[2] = true; return false })
        #expect(state(body) == "B")
        #expect(flag(body, "press_succeeded") == "false")
        #expect(flag(body, "changed") == "absent")
    }

    /// BYP-04: a changed nested output, a changed fader number, and a peer bypass unread on both
    /// reads each withhold State A.
    @Test func byp04OutputChangeIsNotStateA() async {
        let strip = Strip(); strip.onPress = { i in strip.bypassed[i].toggle(); strip.output = .destination("Bus 1") }
        #expect(state(await call(strip)) == "B")
    }

    @Test func byp04NumericChangeIsNotStateA() async {
        let strip = Strip(); strip.onPress = { i in strip.bypassed[i].toggle(); strip.io = ["0|s:AXSlider|s:Volume|-|n:90"] }
        #expect(state(await call(strip)) == "B")
    }

    @Test func byp04UnreadPeerBypassIsRefusedWithZeroPresses() async {
        let strip = Strip(); strip.peerBypassUnread = true
        #expect(state(await call(strip)) == "C")
        #expect(strip.presses.isEmpty)
    }

    /// BYP-05: playback starting during the deciding read stops the press.
    @Test func byp05TransportStartingBeforeThePressIsRefused() async {
        let strip = Strip()
        var reads = 0
        let body = await call(strip, stopped: { reads += 1; return reads == 1 })
        #expect(state(body) == "C")
        #expect(strip.presses.isEmpty)
    }
}
