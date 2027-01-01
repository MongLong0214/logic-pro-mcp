@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite("Logic 13 control writes respect the owning selection")
struct ControlSelectionTests {
    enum Shape: CaseIterable, Sendable { case undo, both, outside, single }
    let names = ["Kick", "Bass", "Keys", "Pad", "Lead"]

    func fixture(_ shape: Shape) -> Logic13SelectFixture {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.restoresMultiple = true
        switch shape {
        case .undo: f.b.setAttribute(f.mixer!, kAXSelectedChildrenAttribute as String, Array(f.strips.prefix(4)))
        case .both: f.selectTogether([0, 1, 2, 3])
        case .outside: f.selectTogether([1, 2, 3, 4])
        case .single: break
        }
        return f
    }

    @Test("A held modifier key stops the write; a key that comes up in time does not", arguments: [true, false])
    func modifierHeld(stays: Bool) async throws {
        let f = fixture(.single)
        let reads = MutableBox(0), wrote = MutableBox(false)
        var runtime = f.runtime
        runtime.modifiersDown = {
            reads.value += 1
            return stays || reads.value < 4 ? .maskCommand : []
        }
        let answer = await ControlSelection.protect(.automation, params: ["index": "0"], runtime: runtime, reading: { _ in "same" }) {
            wrote.value = true
            return .success(HonestContract.encodeStateA(extras: [:]))
        }
        #expect(wrote.value == !stays)
        let body = try #require(sharedJSONObject(answer.message))
        #expect(body["state"] as? String == (stays ? "C" : "A"))
        if stays { do {
            let held = body["modifier_key_held"] as? Bool == true && body["write_attempted"] as? Bool == false
            #expect(held)
        } }
    }

    @Test(arguments: Array(ControlSelection.fields.keys) + ["strip.volume", "strip.pan"], Shape.allCases)
    func membership(operation: String, shape: Shape) async throws {
        let f = fixture(shape)
        let physical = operation == "mixer.rename_exact" || operation.hasPrefix("strip.") || operation.hasPrefix("plugin.") ||
            (operation.hasSuffix("_verified") && operation.hasPrefix("mixer."))
        let binding = physical ? AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer!, strip: f.strips[0],
            document: "file:///tmp/Fix1600.logicx") : nil
        let field = try #require(ControlSelection.fields[operation.replacingOccurrences(of: "strip.", with: "mixer.set_")])
        if field == .master {
            let slider = f.b.element(1_602_000)
            let dim = f.b.element(1_602_001)
            f.b.setAttribute(slider, kAXRoleAttribute as String, kAXSliderRole as String)
            f.b.setAttribute(dim, kAXRoleAttribute as String, kAXButtonRole as String)
            f.b.setAttribute(dim, kAXDescriptionAttribute as String, AXLocalePolicy.masterStripDimButton.canonical)
            f.b.setChildren(f.strips[0], [f.b.element(1_600_400), slider, dim])
        }
        let headerOnly = ["mixer.set_volume", "mixer.set_pan", "track.set_input_monitoring"].contains(operation)
        let isolate = shape == .both || (shape == .undo && !headerOnly)
        let peerReads = MutableBox(0)
        let answer = await AXMixerStripBinding.$current.withValue(binding) {
            await ControlSelection.protect(field, params: ["index": "0"], runtime: f.runtime, reading: { _ in
                peerReads.value += 1
                return "same"
            }) {
                if isolate {
                    #expect(f.mixerSelectedStrip == 0)
                    #expect(await f.verify(0) == .verified)
                } else {
                    #expect(f.events.isEmpty)
                }
                return .success(HonestContract.encodeStateA())
            }
        }
        let body = try #require(decodedJSONObject(answer.message))
        if isolate && field == .master {
            #expect(body["error"] as? String == "selection_not_exclusive")
            #expect(f.events.isEmpty)
            return
        }
        #expect(channelResultIsVerified(answer))
        if isolate {
            do {
                let held = body["selection_restored"] as? Bool == (shape == .both)
                #expect(held)
            }
            if shape == .both {
                #expect(ControlSelection.Mixer.read(f.runtime)?.selected == [0, 1, 2, 3])
                #expect(AccessibilityChannel.ToggleSelection(runtime: f.runtime)?.selected == [true, true, true, true, false])
            }
        } else {
            #expect(peerReads.value == 0)
            #expect(body["selection_restored"] == nil)
            #expect(f.events.isEmpty)
        }
    }

    @Test(arguments: ["track.set_mute", "track.set_solo", "track.set_arm"], Shape.allCases)
    func channelGuardsToggleBeforeCallingItsWriter(operation: String, shape: Shape) async throws {
        let f = fixture(shape)
        let channel = AccessibilityChannel(runtime: f.toggleRuntime(plainSucceeds: true, guarded: true))
        let answer = await channel.execute(operation: operation, params: ["index": "0", "enabled": "true"])
        let body = try #require(decodedJSONObject(answer.message))
        if shape == .undo || shape == .both {
            #expect(f.events.first == "mixer_write:0")
            #expect(f.events.dropFirst().first == "toggle_visible")
        } else {
            #expect(f.events == ["toggle_visible"])
        }
        // Missing checkboxes matter only on peers exposed to this toggle.
        let expected = shape == .both || shape == .undo ? "B" : "A"
        #expect(body["state"] as? String == expected)
    }

    @Test(arguments: ["track.set_mute", "track.set_solo", "track.set_arm"])
    func surfaceStillLeadsWithPostEventDenied(operation: String) async {
        let f = fixture(.single)
        let router = ChannelRouter()
        let mcu = MockChannel(id: .mcu, successEnvelope: HonestContract.encodeStateA())
        await router.register(mcu)
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(plainSucceeds: true, guarded: true)))
        let answer = await router.route(operation: operation, params: ["index": "0", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        #expect(channelResultIsVerified(answer))
        let calls = await mcu.executedOps
        #expect(calls.map { $0.0 } == [operation])
        #expect(f.events.isEmpty)
    }

    @Test(arguments: [Shape.outside, .single, .both])
    func surfaceFallbackRestoresOnlyAnIsolatedGroup(shape: Shape) async throws {
        let f = fixture(shape)
        if shape == .single { f.selectTogether([2]) }
        let original = try #require(ControlSelection.Mixer.read(f.runtime)?.selected)
        let answer = await ControlSelection.protect(.mute, params: ["index": "0"], runtime: f.runtime,
                                                    reading: { _ in "0" }, surface: true) {
            ControlSelection.probe?.mark()
            f.selectTogether([0])
            do {
                let held = ControlSelection.probe?.landed(0) == true
                #expect(held)
            }
            // The fallback receipt has no evidence of the preceding probe.
            // Only a group isolated by protect() belongs to its restoration.
            return .success(HonestContract.encodeStateA())
        }
        let body = try #require(decodedJSONObject(answer.message))
        if shape == .both {
            do {
                let held = body["selection_restored"] as? Bool == true
                #expect(held)
            }
        } else {
            #expect(body["selection_restored"] == nil)
            #expect(f.events.isEmpty)
        }
        let expected = shape == .both ? original : [0]
        #expect(ControlSelection.Mixer.read(f.runtime)?.selected == expected)
    }

    @Test(arguments: ["plugin.insert", "plugin.insert_verified", "plugin.remove", "plugin.set_bypass_verified",
                      "mixer.set_send_level_verified", "mixer.set_send_output_verified", "mixer.set_send_mode_verified",
                      "mixer.set_send_bypass_verified", "mixer.set_output_verified", "mixer.set_side_chain_verified",
                      "mixer.set_volume", "mixer.set_pan"], [Shape.undo, .single])
    func hiddenSelectionIsReadInsideLoan(operation: String, shape: Shape) async throws {
        let f = fixture(shape)
        f.hideMixerWithRegionInFocus()
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer!, strip: f.strips[0],
                                                  document: "file:///tmp/Fix1600.logicx")
        let field = try #require(ControlSelection.fields[operation])
        let answer = await AXMixerStripBinding.$current.withValue(binding) {
            await ControlSelection.protect(field, params: ["index": "0"], runtime: f.runtime,
                                           reading: { _ in "same" }, operation: operation) {
                #expect(f.mixerIsShown)
                #expect(f.mixerSelectedStrip == 0)
                return .success(HonestContract.encodeStateA())
            }
        }
        #expect(channelResultIsVerified(answer))
        #expect(f.events.first == "mixer_shown")
        do {
            let held = f.events.contains("mixer_write:0") == (shape == .undo)
            #expect(held)
        }
        #expect(f.events.last == "mixer_hidden")
        #expect(!f.mixerIsShown)
    }

    @Test func singletonSliderAddsOneMembershipRead() async {
        let f = fixture(.single)
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer!, strip: f.strips[0],
                                                  document: "file:///tmp/Fix1600.logicx")
        var reads = 0
        f.onAttributeRead = { _, _ in reads += 1 }
        let runtime = f.runtime
        _ = binding.currentIndex(runtime: runtime)
        let baseline = reads
        reads = 0
        _ = await AXMixerStripBinding.$current.withValue(binding) {
            await ControlSelection.protect(.volume, params: ["index": "0"], runtime: runtime) {
                #expect(ControlSelection.checkedSlider?.index == 0)
                return .success(HonestContract.encodeStateA())
            }
        }
        #expect(reads == baseline + 1)
        #expect(f.events.isEmpty)
    }

    @Test(arguments: [false, true])
    func unknownMixerDoesNotSkipSurface(visible: Bool) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0, withMixer: visible)
        if let mixer = f.mixer { f.b.removeAttribute(mixer, kAXSelectedChildrenAttribute as String) }
        let router = ChannelRouter()
        let mcu = MockChannel(id: .mcu, successEnvelope: HonestContract.encodeStateA())
        await router.register(mcu)
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(plainSucceeds: true, guarded: true)))
        let answer = await router.route(operation: "track.set_mute", params: ["index": "0", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        #expect(channelResultIsVerified(answer))
        let calls = await mcu.executedOps
        #expect(calls.map { $0.0 } == ["track.set_mute"])
        #expect(f.events.isEmpty)
        if visible {
            let direct = AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { _ in
                #expect(ControlSelection.headerOnly)
                return .success(HonestContract.encodeStateA())
            })
            let header = await direct.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "true"])
            #expect(channelResultIsVerified(header))
            #expect(f.events == ["toggle_visible"])
        }
    }

    @Test func noOpWithMultipleSelectedNeverIsolates() async throws {
        let f = fixture(.both)
        let button = f.b.element(1_605_001)
        f.b.setRole(button, kAXCheckBoxRole as String)
        f.b.setAttribute(button, kAXDescriptionAttribute as String, AXLocalePolicy.trackMuteButton.canonical)
        f.b.setAttribute(button, kAXValueAttribute as String, NSNumber(value: 1))
        f.b.setChildren(button, [])
        f.b.setChildren(f.rows[0], [f.b.element(1_600_200), button])
        let answer = await ControlSelection.protect(.mute, params: ["index": "0"], runtime: f.runtime) {
            Issue.record("a verified no-op reached the writer")
            return .error("unexpected")
        }
        let body = try #require(decodedJSONObject(answer.message))
        #expect(body["action"] as? String == "no-op")
        do {
            let held = body["write_attempted"] as? Bool == false
            #expect(held)
        }
        #expect(f.events.isEmpty)
    }

    @Test func armSweepOwnsPeerSelectionAcrossTheFallback() async throws {
        let f = fixture(.undo)
        let router = ChannelRouter()
        let mcu = MockChannel(id: .mcu, notSent: "use header")
        await router.register(mcu)
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(plainSucceeds: true, guarded: true)))
        let sweep = ControlSelection.ArmSweep()
        for (index, enabled) in [(2, false), (0, true)] {
            let answer = await ControlSelection.$armSweep.withValue(sweep) {
                await router.route(operation: "track.set_arm", params: ["index": String(index), "enabled": String(enabled)],
                                   debugRestriction: .unrestricted)
            }
            #expect(channelResultIsVerified(answer))
            let body = try #require(decodedJSONObject(answer.message))
            #expect(body["selection_restored"] == nil)
        }
        #expect(f.events == ["toggle_visible", "toggle_visible"])
        #expect(ControlSelection.Mixer.read(f.runtime)?.selected == [0, 1, 2, 3])
    }

    @Test(arguments: [[0, 2], [1, 2], [0, 1, 2, 3], [1, 2, 3, 4]], [false, true])
    func armOnlyRestoresSharedSelectionOnceOrReportsLiveArms(group: [Int], loseSelection: Bool) async throws {
        let f = fixture(.single)
        f.selectTogether(group)
        let armed = MutableBox(Set(loseSelection ? [2, 3] : [2]))
        let labels = names
        let router = ChannelRouter()
        await router.register(MockChannel(id: .mcu, notSent: "no single original row"))
        let runtime = f.toggleRuntime(guarded: true) { params in
            guard let index = params["index"].flatMap(Int.init) else { return .error("missing index") }
            #expect(f.mixerSelectedStrip == index)
            #expect(ControlSelection.keyTargets(index, runtime: f.runtime))
            let enable = params["enabled"] == "true"
            if enable { armed.value.insert(index) } else { armed.value.remove(index) }
            if loseSelection { f.selectTogether([4]) }
            return .success(HonestContract.encodeStateA(extras: ["observed": enable, "write_attempted": true]))
        }
        await router.register(AccessibilityChannel(runtime: runtime))
        let result = await TrackDispatcher.handle(command: "arm_only", params: ["index": .int(0)],
            router: router, cache: StateCache(), liveTrackArms: {
                labels.indices.map { .init(name: labels[$0], isArmed: armed.value.contains($0)) }
            })
        let body = try #require(decodedJSONObject(sharedToolText(result)))
        let restored = try #require(body["selection_restored"] as? Bool)
        #expect(restored == !loseSelection)
        if loseSelection {
            #expect(body["error"] as? String == "track_selection_failed")
            #expect(body["armed_now"] as? [Int] == [3])
            #expect(body["armed_track_names"] as? [String] == [labels[3]])
            #expect(f.events == ["mixer_write:2", "toggle_visible"])
            #expect(f.mixerSelectedStrip == 4)
        } else {
            #expect(body["state"] as? String == "A")
            #expect(armed.value == Set([0]))
            #expect(f.events == ["mixer_write:2", "toggle_visible", "mixer_write:0", "toggle_visible",
                                 "mixer_write:\(group[0])"])
            #expect(ControlSelection.Mixer.read(f.runtime)?.selected == group)
            let selected = AccessibilityChannel.ToggleSelection(runtime: f.runtime)?.selected
            #expect(selected == labels.indices.map { group.contains($0) })
        }
    }

    @Test(arguments: [false, true], [false, true])
    func selectCannotCreditARailOnlyNoOp(hidden: Bool, divergent: Bool) async throws {
        let f = fixture(divergent ? .undo : .single)
        if hidden { f.hideMixerWithRegionInFocus() }
        let router = ChannelRouter()
        let transport = MockMCUTransport()
        let cache = StateCache()
        await cache.updateMCUConnection { $0.isConnected = true }
        let mcu = await singleBankMCU(transport: transport, cache: cache,
                             axReadback: .init(readSelectedTrack: { 0 }))
        await router.register(mcu)
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(plainSucceeds: true, guarded: true)))
        let result = await router.route(operation: "track.select", params: ["index": "0"], debugRestriction: .unrestricted)
        #expect(channelResultIsVerified(result))
        let press = [MCUProtocol.encodeButton(.select, strip: 0, on: true),
                     MCUProtocol.encodeButton(.select, strip: 0, on: false)]
        #expect(await transport.sentBytes == (hidden || divergent ? press : []))
        #expect(f.events.isEmpty)
    }

    @Test(arguments: [false, true])
    func hiddenArmUsesSelectForTheKeyWhenMCUDeclinesTheToggle(group: Bool) async throws {
        let f = fixture(.single)
        f.selectTogether(group ? [2, 3] : [2])
        f.hideMixerWithRegionInFocus()
        let router = ChannelRouter(), cache = StateCache()
        let transport = MockMCUTransport()
        await cache.updateMCUConnection { $0.isConnected = true }
        let mcu = await singleBankMCU(transport: transport, cache: cache, axReadback: .init(readSelectedTrack: {
            let packets = await transport.sentBytes
            if packets.isEmpty { return group ? nil : 2 }
            let index = packets.count == 2 ? 3 : 2
            f.selectTogether([index])
            return index
        }))
        await router.register(mcu)
        let runtime = f.toggleRuntime(guarded: true) { _ in
            guard ControlSelection.pressedTrack == 3 else { return .error(Logic13SelectFixture.firstRefusal) }
            #expect(AccessibilityChannel.selectionIsExclusive(index: 3, runtime: f.runtime))
            return .success(HonestContract.encodeStateA(extras: ["write_attempted": true]))
        }
        await router.register(AccessibilityChannel(runtime: runtime))
        let answer = await router.route(operation: "track.set_arm", params: ["index": "3", "enabled": "false"],
                                        debugRestriction: .unrestricted)
        let body = try #require(decodedJSONObject(answer.message))
        // This fixture has no peer arm button, so the group audit stays unverified.
        #expect(body["state"] as? String == (group ? "B" : "A"))
        do {
            let held = body["selection_restored"] as? Bool == !group
            #expect(held)
        }
        #expect(f.events == (group ? ["toggle_hidden"] : ["toggle_hidden", "toggle_hidden"]))
        let rows = group ? [3] : [3, 2]
        let presses = rows.flatMap { row in [MCUProtocol.encodeButton(.select, strip: row, on: true),
                                             MCUProtocol.encodeButton(.select, strip: row, on: false)] }
        #expect(await transport.sentBytes == presses)
    }

    @Test func sameNameNeedsNeitherSelectionNorMixer() async throws {
        let f = Logic13SelectFixture(headers: names, strips: [], selected: 2, withMixer: false)
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true },
            logicRuntime: f.runtime, processRuntime: f.processRuntime, canPostEvents: { false })))
        let answer = await TrackDispatcher.handle(command: "rename",
            params: ["index": .int(0), "name": .string(names[0])], router: router, cache: StateCache())
        let body = try #require(decodedJSONObject(sharedToolText(answer)))
        #expect(body["state"] as? String == "A")
        #expect(body["via"] as? String == "no-op")
        do {
            let held = body["write_attempted"] as? Bool == false
            #expect(held)
        }
        #expect(f.selectedRow == 2)
        #expect(f.events.isEmpty)
    }

    @Test func hiddenUndoGroupWithoutSurfaceOrMixerCannotRename() async throws {
        let f = fixture(.undo)
        f.hideMixerWithRegionInFocus()
        f.mixerCanOpen = false
        f.renamePeers = [1, 2, 3]
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true },
            logicRuntime: f.runtime, processRuntime: f.processRuntime, canPostEvents: { false })))
        let answer = await TrackDispatcher.handle(command: "rename",
            params: ["index": .int(0), "name": .string("TrialName")], router: router, cache: StateCache())
        let body = try #require(decodedJSONObject(sharedToolText(answer)))
        #expect(body["state"] as? String == "C")
        do {
            let held = (body["select_response"] as? String)?.contains("Mixer") == true
            #expect(held)
        }
        #expect(f.events == ["show_blocked"])
    }

    @Test(arguments: [false, true], [false, true])
    func renameChecksUndoSelectionAndAuditsEveryPeer(hidden: Bool, peerMoved: Bool) async throws {
        let f = fixture(.undo)
        if hidden { f.hideMixerWithRegionInFocus() }
        f.renamePeers = peerMoved ? [2] : []
        let logic = AXLogicProElements.Runtime(logicProPID: { 1_600_900 }, ax: f.runtime.ax,
            observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
        let channel = AccessibilityChannel(runtime: .axBacked(isTrusted: { true }, isLogicProRunning: { true },
            hasVisibleWindow: { true }, logicRuntime: logic,
            trackRenameMouseRuntime: .init(postMouseEvent: { _, _, _ in false }, postKeyEvent: { _ in false },
                postUnicodeScalar: { _ in false }, sleepMicros: { _ in }, canPost: { false }),
            processRuntime: f.processRuntime, canPostEvents: { false }))
        let router = ChannelRouter()
        await router.register(channel)
        let answer = await TrackDispatcher.handle(command: "rename", params: ["index": .int(0), "name": .string("TrialName")],
            router: router, cache: StateCache())
        let body = try #require(decodedJSONObject(sharedToolText(answer)))
        #expect(body["state"] as? String == (peerMoved ? "B" : "A"))
        #expect(f.events.filter { $0.hasPrefix("mixer_") || $0.hasPrefix("rename:") } ==
            (hidden ? ["mixer_shown", "mixer_write:0", "rename:0", "mixer_hidden"] : ["mixer_write:0", "rename:0"]))
        if peerMoved {
            #expect(body["changed_peers"] as? [String] == ["Keys"])
            #expect(body["peer_names_after"] as? [String] == ["TrialName"])
        }
    }

    @Test(arguments: ["mixer.set_output_verified", "mixer.set_send_output_verified",
                      "mixer.set_send_mode_verified", "mixer.set_input_bus_verified",
                      "mixer.set_send_bypass_verified", "plugin.set_bypass_verified",
                      "plugin.insert_verified", "mixer.set_side_chain_verified"], [false, true])
    func redrawAfterRoutingWrite(operation: String, shared: Bool) async throws {
        let f = fixture(.single)
        let selected = shared ? [0, 2] : [2]
        f.selectTogether(selected)
        let field = try #require(ControlSelection.fields[operation])
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer!, strip: f.strips[0],
                                                 document: "file:///tmp/Fix1600.logicx")
        // Replace the peer controls as well as all strips. The level's display
        // precision changes, but its raw value and every routing fact stay put.
        func draw(_ base: Int) {
            let button = f.b.element(base)
            f.b.setRole(button, kAXButtonRole as String)
            f.b.setChildren(button, [])
            var controls = [f.b.element(1_600_402)]
            switch field {
            case .input, .output:
                let help = field == .input ? AXLocalePolicy.inputSlotHelpKeyword : AXLocalePolicy.outputSlotHelpKeyword
                f.b.setAttribute(button, kAXHelpAttribute, help.canonical)
                f.b.setAttribute(button, kAXDescriptionAttribute, "Bus 7")
                controls.append(button)
            case .insertState, .inserts:
                let group = f.b.element(base + 1), bypass = f.b.element(base + 2)
                f.b.setRole(group, kAXGroupRole as String)
                f.b.setAttribute(group, kAXDescriptionAttribute, "Compressor")
                f.b.setRole(bypass, kAXCheckBoxRole as String)
                f.b.setAttribute(bypass, kAXDescriptionAttribute, AXLocalePolicy.pluginBypassControl.canonical)
                f.b.setAttribute(bypass, kAXValueAttribute, 0)
                f.b.setAttribute(button, kAXDescriptionAttribute, AXLocalePolicy.pluginSlotOpenControl.canonical)
                f.b.setChildren(group, [bypass, button])
                controls.append(group)
            default:
                f.b.setAttribute(button, kAXHelpAttribute, AXLocalePolicy.sendSlotHelpKeyword.canonical)
                controls.append(button)
                if field == .sends || field == .sendBypass {
                    let group = f.b.element(base + 1), bypass = f.b.element(base + 2)
                    let list = f.b.element(base + 3), knob = f.b.element(base + 4)
                    f.b.setRole(group, kAXGroupRole as String)
                    f.b.setAttribute(group, kAXDescriptionAttribute, "Bus 7")
                    f.b.setRole(bypass, kAXCheckBoxRole as String)
                    f.b.setAttribute(bypass, kAXValueAttribute, 0)
                    f.b.setRole(list, kAXButtonRole as String)
                    f.b.setChildren(group, [bypass, list])
                    f.b.setRole(knob, kAXSliderRole as String)
                    f.b.setAttribute(knob, kAXHelpAttribute, AXLocalePolicy.sendLevelKnobHelpKeyword.canonical)
                    f.b.setAttribute(knob, kAXValueAttribute, 0.5)
                    f.b.setAttribute(knob, kAXValueDescriptionAttribute, base == 1_620_000 ? "-6 dB" : "-6.0 dB")
                    controls += [group, knob]
                }
            }
            f.b.setChildren(f.strips[2], controls)
        }
        draw(1_620_000)
        let old = f.b.element(1_620_000), fresh = f.b.element(1_621_000)
        var reads = [0, 0]
        // The region observation walks the window by role, also when nothing is shared.
        f.onAttributeRead = { element, attribute in
            guard shared || attribute != kAXRoleAttribute as String else { return }
            if CFEqual(element, old) { reads[0] += 1 }
            if CFEqual(element, fresh) { reads[1] += 1 }
        }
        let result = await ControlSelection.protect(field, params: ["slot": "0"], runtime: f.runtime,
                                                    binding: binding, operation: operation) {
            #expect(f.mixerSelectedStrip == (shared ? 0 : 2))
            f.redrawStrips()
            draw(1_621_000)
            return .success(HonestContract.encodeStateA(extras: ["write_attempted": true]))
        }
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["state"] as? String == "A")
        if shared {
            do {
                let held = body["selection_restored"] as? Bool == true
                #expect(held)
            }
            #expect(reads.allSatisfy { $0 > 0 })
        } else {
            #expect(reads == [0, 0])
            #expect(body["selection_restored"] == nil)
            #expect(f.events.isEmpty)
        }
        #expect(ControlSelection.Mixer.read(f.runtime)?.selected == selected)
        #expect(AccessibilityChannel.ToggleSelection(runtime: f.runtime)?.selected == names.indices.map(selected.contains))
    }

    @Test func changedOutputAfterRedrawNamesThePeerAndRestoresTheGroup() async throws {
        let f = fixture(.single)
        f.selectTogether([0, 2])
        let button = f.b.element(1_622_000)
        f.b.setRole(button, kAXButtonRole as String)
        f.b.setAttribute(button, kAXHelpAttribute, AXLocalePolicy.outputSlotHelpKeyword.canonical)
        f.b.setAttribute(button, kAXDescriptionAttribute, "Bus 7")
        f.b.setChildren(f.strips[2], [f.b.element(1_600_402), button])
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer!, strip: f.strips[0],
                                                 document: "file:///tmp/Fix1600.logicx")
        let result = await ControlSelection.protect(.output, params: [:], runtime: f.runtime, binding: binding) {
            f.redrawStrips()
            f.b.setAttribute(button, kAXDescriptionAttribute, "Bus 8")
            return .success(HonestContract.encodeStateA(extras: ["write_attempted": true]))
        }
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["state"] as? String == "B")
        #expect(body["changed_peers"] as? [String] == ["Keys"])
        do {
            let held = body["selection_restored"] as? Bool == true
            #expect(held)
        }
        #expect(ControlSelection.Mixer.read(f.runtime)?.selected == [0, 2])
    }

    @Test func paddingDoesNotChangePeerSends() {
        let empty = SendSlotObservation(ordinal: 0, state: .observedEmpty)
        var occupied = SendSlotObservation(ordinal: 0, state: .occupiedKnownDestination, levelRaw: 0.5,
                                           bypassed: false, destinationDisplay: "Bus 7")
        let before = ControlSelection.Snapshot.sendFacts(.init(slots: [occupied], clusters: []))
        occupied.ordinal = 1
        #expect(ControlSelection.Snapshot.sendFacts(.init(slots: [empty, occupied], clusters: [])) == before)
        occupied.bypassed = true
        #expect(ControlSelection.Snapshot.sendFacts(.init(slots: [empty, occupied], clusters: [])) != before)
    }

    @Test func sendFactsIgnorePresentationAndDetectModeChanges() {
        var slot = SendSlotObservation(ordinal: 1, state: .occupiedUnknownDestination, levelRaw: 0.5,
                                       levelDescription: "-6 dB", bypassed: false, destinationDisplay: "Bus 7")
        slot.mode = "post_fader"
        let before = ControlSelection.Snapshot.SendFact(slot)
        slot.levelDescription = "-6.0 dB"
        slot.modeSource = "new popup"
        #expect(ControlSelection.Snapshot.SendFact(slot) == before)
        slot.mode = "pre_fader"
        #expect(ControlSelection.Snapshot.SendFact(slot) != before)
    }

    @Test(arguments: ["plugin.insert", "plugin.insert_verified"], [false, true])
    func insertRebindsOnlyUnambiguousRedrawnStrips(operation: String, ambiguous: Bool) async throws {
        let labels = ambiguous ? ["Kick", "Bass", "Keys", "Pad", "Pad"] : names
        let f = Logic13SelectFixture(headers: labels, strips: inOrder(labels), selected: 0)
        f.restoresMultiple = true
        f.selectTogether([0, 1, 2, 4])
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer!, strip: f.strips[0],
            document: "file:///tmp/Fix1600.logicx")
        let result = await ControlSelection.protect(.inserts, params: ["track": "0"], runtime: f.runtime,
                                                    binding: binding, operation: operation) {
            #expect(f.mixerSelectedStrip == 0)
            f.redrawStrips()
            return .success(HonestContract.encodeStateA(extras: ["write_attempted": true]))
        }
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["state"] as? String == (ambiguous ? "B" : "A"))
        do {
            let held = body["selection_restored"] as? Bool == !ambiguous
            #expect(held)
        }
        let expected = ambiguous ? [0] : [0, 1, 2, 4]
        #expect(ControlSelection.Mixer.read(f.runtime)?.selected == expected)
        #expect(AccessibilityChannel.ToggleSelection(runtime: f.runtime)?.selected == labels.indices.map { expected.contains($0) })
    }

    @Test func insertCanAuditANamedSlotWithoutABypassValue() throws {
        let f = fixture(.both)
        let slot = f.b.element(1_612_000), bypass = f.b.element(1_612_001), open = f.b.element(1_612_002)
        f.b.setAttribute(slot, kAXRoleAttribute, kAXGroupRole)
        f.b.setAttribute(slot, kAXDescriptionAttribute, "Compressor")
        f.b.setAttribute(bypass, kAXRoleAttribute, kAXCheckBoxRole)
        f.b.setAttribute(bypass, kAXDescriptionAttribute, AXLocalePolicy.pluginBypassControl.canonical)
        f.b.setAttribute(open, kAXRoleAttribute, kAXButtonRole)
        f.b.setAttribute(open, kAXDescriptionAttribute, AXLocalePolicy.pluginSlotOpenControl.canonical)
        f.b.setChildren(slot, [bypass, open])
        f.b.setChildren(f.strips[1], [f.b.element(1_600_401), slot])
        let mixer = try #require(ControlSelection.Mixer.read(f.runtime))
        func peer(_ field: ControlSelection.Field) -> String? {
            ControlSelection.Snapshot(runtime: f.runtime, rail: nil, mixer: mixer, index: 0, field: field).value(1)
        }
        do {
            let held = peer(.inserts)?.contains("Compressor") == true
            #expect(held)
        }
        #expect(peer(.insertState) == nil)
    }

    @Test("969: Mixer redraw after a multi-selection retains the same physical rail")
    func stackSelectionSurvivesStripRedraw() {
        let f = fixture(.single)
        f.onAttributeRead = { [weak f] _, _ in
            guard let f, f.events.contains("mixer_write:1") else { return }
            f.onAttributeRead = nil
            f.redrawStrips()
        }
        #expect(AXTrackStackSurface(runtime: f.runtime).select(rows: [1, 3]))
        #expect(f.events == ["mixer_write:1"])
        #expect(ControlSelection.Mixer.read(f.runtime)?.selected == [1, 3])
    }

    @Test("1688: under the sheet the held rows and their selection are read, not the whole rail")
    func heldRowsAreCheckedByElementAndSelection() throws {
        let f = fixture(.single)
        let surface = AXTrackStackSurface(runtime: f.runtime)
        let rows = try #require(surface.rows())
        #expect(surface.select(rows: [1, 3]))
        #expect(surface.holds(rows, selected: [1, 3]))
        #expect(!surface.holds(rows, selected: [1]))
        #expect(!surface.holds(rows, selected: [0, 1, 3]))
        #expect(!surface.holds(Array(rows.dropLast()), selected: [1, 3]))
        var swapped = rows
        swapped.swapAt(1, 3)
        #expect(!surface.holds(swapped, selected: [1, 3]))
        f.b.setAttribute(f.window, kAXDocumentAttribute, "file:///tmp/Other.logicx")
        let bound = AXTrackStackSurface(runtime: f.runtime, project: (f.window, "file:///tmp/Fix1600.logicx"))
        #expect(!bound.holds(rows, selected: [1, 3]))
    }

    @Test("969: same indices in a replacement project cannot certify selection")
    func stackSelectionLosesProject() {
        let f = fixture(.single)
        f.onAttributeRead = { [weak f] _, _ in
            guard let f, f.events.contains("mixer_write:1") else { return }
            f.onAttributeRead = nil
            f.b.setAttribute(f.window, kAXDocumentAttribute, "file:///tmp/Other.logicx")
        }
        #expect(!AXTrackStackSurface(runtime: f.runtime).select(rows: [1, 3]))
        #expect(f.events == ["mixer_write:1"])
    }

    @Test func stackSelectionDoesNotTrustAnExclusiveRailAfterUndo() {
        let f = fixture(.undo)
        let surface = AXTrackStackSurface(runtime: f.runtime)
        #expect(surface.select(rows: [0]))
        #expect(f.events == ["mixer_write:0"])
        #expect(ControlSelection.Mixer.read(f.runtime)?.selected == [0])
    }

    @Test func sharedChannelStopsBeforeOSCorAXBypass() async throws {
        let f = fixture(.both)
        f.sharedChannelPeer = 1
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer!, strip: f.strips[0],
                                                 document: "file:///tmp/Fix1600.logicx")
        let router = ChannelRouter(), osc = MockChannel(id: .osc, successEnvelope: HonestContract.encodeStateA())
        await router.register(osc)
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true)))
        let result = await AXMixerStripBinding.$current.withValue(binding) {
            await router.route(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "true"],
                               debugRestriction: .unrestricted)
        }
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["error"] as? String == "selection_not_exclusive")
        #expect(body["hc_schema"] as? Int == 2)
        #expect(await osc.executedOps.isEmpty)
    }

    @Test func measuredHostSkipsInertRail() {
        let f = fixture(.undo)
        let runtime = AXLogicProElements.Runtime(logicProPID: { 1_600_900 }, ax: f.runtime.ax,
            observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
        #expect(AXLogicProElements.selectTrackOutcome(at: 2, runtime: runtime) == .selected)
        #expect(f.events == ["mixer_write:2"])
    }

    @Test func outsideToggleUsesTheNamedStripButtonWithoutRetargetingKeys() async {
        let f = fixture(.outside)
        let button = f.b.element(1_603_000)
        f.b.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole as String)
        f.b.setAttribute(button, kAXDescriptionAttribute as String, "mute")
        f.b.setAttribute(button, kAXValueAttribute as String, "off")
        f.b.setChildren(f.strips[0], [f.b.element(1_600_400), button])
        let result = await ControlSelection.protect(.mute, params: ["index": "0"], runtime: f.runtime,
                                                    reading: { _ in "0" }) {
            let target = ControlSelection.directedButton(0, name: AXLocalePolicy.trackMuteButton.canonical, runtime: f.runtime)
            do {
                let held = target.map { CFEqual($0, button) } == true
                #expect(held)
            }
            #expect(!ControlSelection.keyTargets(0, runtime: f.runtime))
            return .success(HonestContract.encodeStateA())
        }
        #expect(channelResultIsVerified(result))
        #expect(f.events.isEmpty)
    }

    @Test func missingMixerStopsBeforeTheControl() async throws {
        let f = Logic13SelectFixture(headers: names, strips: [], selected: 0, withMixer: false)
        f.alsoSelect(1)
        let answer = await ControlSelection.protect(.pan, params: ["index": "0"], runtime: f.runtime) {
            Issue.record("missing Mixer reached the setter")
            return .success("")
        }
        let body = try #require(decodedJSONObject(answer.message))
        #expect(body["at_risk_tracks"] as? [String] == ["Bass"])
    }

    @Test func sharedChannelStopsBeforeTheControl() async throws {
        let f = fixture(.both)
        f.sharedChannelPeer = 1
        let result = await ControlSelection.protect(.volume, params: ["index": "0"], runtime: f.runtime) {
            Issue.record("shared channel reached the setter")
            return .success("")
        }
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["error"] as? String == "selection_not_exclusive")
        #expect(body["at_risk_tracks"] as? [String] == ["Bass", "Keys", "Pad"])
    }

    @Test func ignoredMultipleRestoreLeavesOnlyTargetAndReportsIt() async throws {
        let f = fixture(.both)
        f.mixerWritesAccepted = 1
        let result = await ControlSelection.protect(.pan, params: ["index": "0"], runtime: f.runtime, reading: { _ in "0" }) {
            .success(HonestContract.encodeStateA())
        }
        let body = try #require(decodedJSONObject(result.message))
        do {
            let held = body["selection_restored"] as? Bool == false
            #expect(held)
        }
        #expect(body["rail_selected_after"] as? [Int] == [0])
        #expect(body["mixer_selected_after"] as? [Int] == [0])
    }

    @Test(arguments: [Shape.both, .outside], [true, false])
    func automationAuditsOnlyExposedPeers(shape: Shape, drawn: Bool) async throws {
        let f = fixture(shape)
        let groups = f.strips.indices.map { i -> AXUIElement in
            let group = f.b.element(1_602_100 + i)
            f.b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
            f.b.setAttribute(group, kAXDescriptionAttribute as String, "Read, automation enabled")
            let box = f.b.element(1_602_200 + i)
            f.b.setAttribute(box, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            f.b.setAttribute(box, kAXValueAttribute as String, NSNumber(value: 1))
            f.b.setChildren(group, [box])
            f.b.setChildren(f.strips[i], [f.b.element(1_600_400 + i), group])
            f.b.setFrame(group, x: 20 + CGFloat(i) * 80, y: drawn ? 500 : 300, width: 66, height: 22)
            return group
        }
        f.b.setFrame(f.mixer!, x: 0, y: 400, width: 400, height: 300)
        let answer = await ControlSelection.protect(.automation, params: ["index": "0"], runtime: f.runtime) {
            f.b.setAttribute(groups[1], kAXDescriptionAttribute as String, "Touch, automation enabled")
            return .success(HonestContract.encodeStateA(extras: ["verified": true]))
        }
        let body = try #require(decodedJSONObject(answer.message))
        if shape == .outside {
            #expect(channelResultIsVerified(answer))
            #expect(body["changed_peers"] == nil)
            #expect(f.events.isEmpty)
            return
        }
        #expect(body["state"] as? String == "B")
        do {
            let held = body["verified"] as? Bool == false
            #expect(held)
        }
        // #2076: a peer out of view keeps its old text, so it counts as unread and never as unchanged.
        #expect(body["changed_peers"] as? [String] == (drawn ? ["Bass"] : []))
        #expect(body["unreadable_peers"] as? [String] == (drawn ? [] : ["Bass", "Keys", "Pad"]))
    }
}

extension ControlSelectionTests {
    private func arrange(_ f: Logic13SelectFixture, selected: [Int], button: String, hidden: Bool) {
        let b = f.b
        if hidden { f.hideMixerWithRegionInFocus() }
        let content = b.element(1_608_000), bar = b.element(1_600_060), record = b.element(1_608_001)
        b.setRole(content, kAXGroupRole as String)
        b.setAttribute(content, kAXDescriptionAttribute, "Tracks contents")
        b.setRole(bar, kAXGroupRole as String)
        b.setAttribute(bar, kAXDescriptionAttribute, "Control Bar")
        b.setRole(record, kAXCheckBoxRole as String)
        b.setAttribute(record, kAXTitleAttribute, "Record")
        b.setAttribute(record, kAXValueAttribute, 0)
        b.setChildren(record, [])
        b.setChildren(bar, b.makeAXRuntime().children(bar) + [record])
        b.setFrame(f.window, x: 0, y: 0, width: 1200, height: 600)
        for (i, row) in f.rows.enumerated() {
            let y = CGFloat(100 + 60 * i)
            b.setFrame(row, x: 0, y: y, width: 200, height: 40)
            if i == 3 || (i == 2 && selected != [3]) {
                let item = b.element(1_608_010 + i)
                f.regionsByTrack[i] = item
                b.setRole(item, kAXLayoutItemRole as String)
                b.setAttribute(item, kAXDescriptionAttribute, names[i])
                b.setAttribute(item, kAXHelpAttribute, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
                b.setFrame(item, x: 240, y: y + 8, width: 320, height: 24)
                b.setAttribute(item, kAXSelectedAttribute, selected.contains(i))
                b.setChildren(item, [])
            }
        }
        b.setChildren(content, [2, 3].compactMap { f.regionsByTrack[$0] })
        b.setChildren(f.window, b.makeAXRuntime().children(f.window) + (hidden ? [] : [bar]) + [content])
        let control = b.element(1_608_020)
        b.setRole(control, kAXCheckBoxRole as String)
        b.setAttribute(control, kAXDescriptionAttribute, button == "Record" ? "Record Enable" : button)
        b.setAttribute(control, kAXValueAttribute, 0)
        b.setChildren(control, [])
        b.setChildren(f.rows[3], b.makeAXRuntime().children(f.rows[3]) + [control])
    }

    @Test(arguments: ["mute", "solo", "arm", "arm_only"], [false, true])
    func returnedTrackAlsoReturnsRegions(command: String, hidden: Bool) async throws {
        for surface in [false, true] {
            for selected in [[], [3], [2, 3]] {
                try await checkRegionReturn(command, hidden, surface, selected)
            }
        }
    }

    @Test func preparedSelectionWithoutAWriteDoesNotReadRegionsAgain() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        arrange(f, selected: [3], button: "Mute", hidden: false)
        let region = try #require(f.regionsByTrack[3])
        var reads = 0
        f.onAttributeRead = { element, attribute in
            if CFEqual(element, region), attribute == kAXSelectedAttribute as String { reads += 1 }
        }
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { _ in
            ControlSelection.regions?.prepare(f.runtime)
            return .success(HonestContract.encodeStateA())
        }))
        let answer = await router.route(operation: "track.set_mute", params: ["index": "3", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        #expect(reads == 1)
        #expect(f.selectionHistory.isEmpty && f.regionWrites == 0)
        #expect(!answer.message.contains("region_selection"))
    }

    @Test func ignoredRegionWriteIsReportedAfterTheKey() async throws {
        try await checkRegionReturn("mute", false, false, [3], ignored: true)
    }

    @Test func armSweepKeepsTheBaselineAcrossTwoMCUProbes() async throws {
        try await checkRegionReturn("arm_only", false, true, [2, 3], disarmPeer: true)
    }

    @Test func armSweepReportsIncompleteRegionInventory() async throws {
        try await checkRegionReturn("arm_only", false, true, [3], unreadable: true)
    }

    private func checkRegionReturn(_ command: String, _ hidden: Bool, _ surface: Bool,
                                   _ selected: [Int], ignored: Bool = false, disarmPeer: Bool = false,
                                   unreadable: Bool = false) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        let button = command == "mute" ? "Mute" : command == "solo" ? "Solo" : "Record"
        arrange(f, selected: selected, button: button, hidden: hidden)
        if unreadable { f.b.removeAttribute(try #require(f.regionsByTrack[3]), kAXHelpAttribute) }
        f.ignoreRegionWrites = ignored
        let logic = AXLogicProElements.Runtime(logicProPID: { f.pid }, ax: f.runtime.ax,
            executeAppleScript: f.runtime.executeAppleScript, onScreenWindowList: { [] },
            observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
        let post: @Sendable () -> Bool = {
            guard f.selectedRow == 3 else { return false }
            f.b.setAttribute(f.b.element(1_608_020), kAXValueAttribute, 1)
            return true
        }
        let keys = AXMouseHelper.Runtime(postMouseEvent: { _, _, _ in false }, postKeyEvent: { _ in post() },
            postUnicodeScalar: { _ in false }, sleepMicros: { _ in }, postFlaggedKeyEvent: { _, _ in post() })
        let router = ChannelRouter(), cache = StateCache()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { params in
            AccessibilityChannel.defaultSetTrackToggle(params: params, button: button, runtime: logic,
                keyRuntime: keys, processRuntime: f.processRuntime, environment: [:])
        }))
        if surface {
            let transport = MockMCUTransport()
            await cache.updateMCUConnection { $0.isConnected = true }
            let function: MCUProtocol.ButtonFunction = command == "mute" ? .mute : command == "solo" ? .solo : .recArm
            let read: @Sendable (Int) async -> Bool? = { row in
                let packets = await transport.sentBytes
                let presses = packets.filter { $0 == MCUProtocol.encodeButton(function, strip: row, on: true) }
                return (disarmPeer && row == 1) != (presses.count % 2 == 1)
            }
            await router.register(await singleBankMCU(transport: transport, cache: cache, axReadback: .init(
                readSelectedTrack: {
                    let packets = await transport.sentBytes
                    for row in [1, 2, 3] where packets.last == MCUProtocol.encodeButton(.select, strip: row, on: false) {
                        if f.selectedRow != row { f.pressSelect(row) }
                    }
                    return f.selectedRow
                }, selectTrack: { _ in .notSent("AX refused") }, readMuted: read, readSoloed: read, readArmed: read)))
        }
        let message: String
        if command == "arm_only" {
            let labels = names
            let answer = await TrackDispatcher.handle(command: command, params: ["index": .int(3)],
                router: router, cache: cache, liveTrackArms: {
                    labels.indices.map { .init(name: labels[$0], isArmed: disarmPeer && $0 == 1) }
                })
            message = sharedToolText(answer)
        } else {
            let answer = await router.route(operation: "track.set_\(command)",
                params: ["index": "3", "enabled": "true"], debugRestriction: .unrestricted)
            message = answer.message
        }
        let body = try #require(decodedJSONObject(message))
        #expect(body["state"] as? String == "A", "\(message)")
        if command != "arm_only" {
            #expect(body[surface ? "write_source" : "route"] as? String == (surface ? "mcu" : "keyboard_key_command"))
        }
        #expect(f.selectionHistory == (disarmPeer ? [1, 2, 3, 2] : [3, 2]))
        #expect(f.selectedRow == 2)
        if unreadable {
            let missing = try #require(body["region_selection_before_unreadable"] as? Bool)
            #expect(missing && f.regionWrites == 0)
            #expect(body["region_selection_restored"] == nil)
            return
        }
        #expect(f.selectedRegions == (ignored ? [] : selected))
        // After the peer disarm, returning to 2 auto-selects its region.
        // The final return leaves that bit set, so only 3 needs a toggle.
        // With none selected before, Select 3 selects its region and the way back drops it again (LB-186).
        #expect(f.regionWrites == (disarmPeer ? 1 : selected.count))
        #expect(body["region_selection_before_unreadable"] == nil)
        if selected.isEmpty {
            #expect(body["region_selection_restored"] == nil)
        } else {
            let restored = try #require(body["region_selection_restored"] as? Bool)
            #expect(restored == !ignored)
        }
    }
}
