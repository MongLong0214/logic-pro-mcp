@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// A press is judged by the state it was made for, and nothing is pressed without knowing it.
@Suite("Press: the state decides, not the answer")
struct NativePressTests {
    /// The Logic 13 control bar: check boxes by description and the Stop button by identifier.
    /// Every press takes; `answersSuccess: false` answers it as failed all the same (LB-59, #1991).
    private final class Bar: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let app: AXUIElement
        let stop: AXUIElement
        private let boxes: [String: AXUIElement]
        private let lock = NSLock()
        private var on: Set<String>
        private var presses: [String] = []
        let answersSuccess: Bool
        let unreadable: Set<String>

        init(on: Set<String> = [], answersSuccess: Bool = true, unreadable: Set<String> = []) {
            self.on = on
            self.answersSuccess = answersSuccess
            self.unreadable = unreadable
            app = builder.element(19_910)
            let window = builder.element(19_911), bar = builder.element(19_912)
            stop = builder.element(19_913)
            var boxes: [String: AXUIElement] = [:]
            for (i, name) in ["재생", "녹음", "사이클", "메트로놈", "카운트 인", "오토펀치"].enumerated() {
                let box = builder.element(19_920 + i)
                builder.setAttribute(box, kAXRoleAttribute as String, kAXCheckBoxRole as String)
                builder.setAttribute(box, kAXDescriptionAttribute as String, name)
                boxes[name] = box
            }
            self.boxes = boxes
            builder.setAttribute(app, kAXMainWindowAttribute as String, window)
            builder.setChildren(window, [bar])
            builder.setAttribute(bar, kAXRoleAttribute as String, kAXGroupRole as String)
            builder.setAttribute(bar, kAXDescriptionAttribute as String, "컨트롤 막대")
            builder.setAttribute(stop, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(stop, kAXIdentifierAttribute as String,
                                 AXLogicProElements.controlBarStopButtonIdentifier)
            builder.setChildren(bar, [stop] + boxes.values)
        }

        var performed: [String] { lock.withLock { presses } }
        func isOn(_ name: String) -> Bool { lock.withLock { on.contains(name) } }

        func runtime() -> AXLogicProElements.Runtime {
            builder.makeLogicRuntime(
                appElement: app,
                attributeValueHandler: { [self] element, attribute in
                    guard attribute == kAXValueAttribute as String,
                          let name = boxes.first(where: { $0.value == element })?.key else { return nil }
                    if unreadable.contains(name) { return .some(nil) }
                    return .some(NSNumber(value: isOn(name)))
                },
                setAttributeHandler: nil,
                performActionHandler: { [self] element, action in
                    lock.withLock {
                        if element == stop {
                            presses.append("Stop:\(action)")
                            on.subtract(["재생", "녹음"])
                        } else if let name = boxes.first(where: { $0.value == element })?.key {
                            presses.append("\(name):\(action)")
                            if on.remove(name) == nil { on.insert(name) }
                        }
                    }
                    return answersSuccess
                }
            )
        }

        func press(_ name: String) -> ChannelResult {
            AccessibilityChannel.defaultToggleTransportButton(named: name, runtime: runtime())
        }
    }

    private func body(_ result: ChannelResult) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    }

    /// Old code: AXConfirm after an AXPress answered as failed switched the toggle back.
    @Test("a toggle whose press is answered as failed is pressed once and verified", arguments: [
        ("Cycle", "사이클"), ("Metronome", "메트로놈"), ("CountIn", "카운트 인"), ("AutoPunch", "오토펀치"),
    ])
    func refusedAnswerIsNotASecondPress(name: String, description: String) throws {
        let bar = Bar(answersSuccess: false)
        let result = bar.press(name)
        #expect(bar.performed == ["\(description):\(kAXPressAction)"])
        #expect(bar.isOn(description))
        #expect(result.isSuccess)
        let reply = try body(result)
        #expect(reply["state"] as? String == "A")
        #expect(reply["ax_status"] != nil)
    }

    @Test("a toggle whose state cannot be read is not pressed", arguments: [
        ("Cycle", "사이클"), ("Metronome", "메트로놈"), ("CountIn", "카운트 인"), ("Play", "재생"),
    ])
    func unreadableStateSendsNothing(name: String, description: String) {
        let bar = Bar(unreadable: [description])
        let result = bar.press(name)
        #expect(bar.performed.isEmpty)
        #expect(result.isNotSent)
    }

    /// Measured live: with Play hidden and the popover open, `play` pressed the popover's "Play", which
    /// shows the control again, and answered State A while nothing played.
    @Test("the check boxes of the open Customize popover are not the bar's controls", arguments: [
        ("Cycle", "사이클"), ("Play", "재생"),
    ])
    func customizePopoverIsNotTheBar(name: String, description: String) {
        let bar = Bar()
        let popover = bar.builder.element(19_950), option = bar.builder.element(19_951)
        bar.builder.setAttribute(popover, kAXRoleAttribute as String, "AXPopover")
        bar.builder.setAttribute(option, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        bar.builder.setAttribute(option, kAXDescriptionAttribute as String, description)
        bar.builder.setAttribute(option, kAXValueAttribute as String, NSNumber(value: 0))
        bar.builder.setChildren(popover, [option])
        bar.builder.setChildren(bar.builder.element(19_912), [popover])
        #expect(bar.press(name).isNotSent)
        #expect(bar.performed.isEmpty)
    }

    /// The Tempo tab comes on but no table can be read: nothing is written and the pane is as before.
    @Test("a Tempo List that cannot be read leaves the List Editors pane as it was", arguments: [false, true])
    func unreadableTempoListRestoresThePane(shown: Bool) throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(19_960), window = b.element(19_961), bar = b.element(19_962), slider = b.element(19_963)
        let pane = b.element(19_964), group = b.element(19_965)
        let tabs = (0..<4).map { b.element(19_966 + $0) }
        func set(_ e: AXUIElement, _ role: String, _ description: String, _ value: Any?) {
            b.setAttribute(e, kAXRoleAttribute as String, role)
            b.setAttribute(e, kAXDescriptionAttribute as String, description)
            if let value { b.setAttribute(e, kAXValueAttribute as String, value) }
        }
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(window, kAXModalAttribute as String, false)
        b.setChildren(window, [bar, group])
        set(bar, kAXGroupRole as String, "컨트롤 막대", nil)
        b.setChildren(bar, [slider, pane])
        set(slider, kAXSliderRole as String, "템포", NSNumber(value: 120.0))
        set(pane, kAXCheckBoxRole as String, "목록 편집기", NSNumber(value: shown))
        b.setAttribute(pane, kAXIdentifierAttribute as String, "controlBar/listEditorsButton")
        set(group, kAXRadioGroupRole as String, "", nil)
        b.setChildren(group, tabs)
        for (tab, name) in zip(tabs, ["이벤트", "마커", "템포", "조표 및 박자표"]) {
            set(tab, kAXRadioButtonRole as String, name, NSNumber(value: name == "이벤트"))
        }
        final class Shown: @unchecked Sendable { var tempo = false }
        let seen = Shown()
        let runtime = b.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { element, _ in
            if element == tabs[2] { seen.tempo = true }
            if element == pane {
                let on = (b.attributeValue(pane, kAXValueAttribute as String) as? NSNumber)?.boolValue == true
                b.setAttribute(pane, kAXValueAttribute as String, NSNumber(value: !on))
            } else if tabs.contains(element) {
                for tab in tabs { b.setAttribute(tab, kAXValueAttribute as String, NSNumber(value: tab == element)) }
            }
            return false
        })
        let result = AccessibilityChannel.defaultSetTempo(params: ["tempo": "120.5"], runtime: runtime)
        let attempted = try #require(try body(result)["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(seen.tempo)
        #expect((b.attributeValue(tabs[0], kAXValueAttribute as String) as? NSNumber)?.intValue == 1)
        #expect((b.attributeValue(pane, kAXValueAttribute as String) as? NSNumber)?.intValue == (shown ? 1 : 0))
        #expect((b.attributeValue(slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 120)
    }

    @Test("a time is not typed into the Go To Position dialog's bar field")
    func timecodeIsNotTyped() async {
        let channel = CGEventChannel(runtime: .init(
            isLogicProRunning: { true }, logicProPID: { 4242 },
            postKeyEvent: { _, _, _ in Issue.record("a key was posted"); return true }, sleepMicros: { _ in }))
        #expect(await channel.execute(operation: "transport.goto_position", params: ["position": "00:00:08:12"]).isNotSent)
    }

    @Test("Stop ends playback and recording with one press of the Stop button")
    func stopPressesTheStopButtonOnce() {
        let bar = Bar(on: ["재생", "녹음"])
        #expect(bar.press("Stop").isSuccess)
        #expect(bar.performed == ["Stop:\(kAXPressAction)"])
    }

    /// On a stopped transport the same button is Go to Beginning.
    @Test("Stop on a stopped transport presses nothing")
    func stopOnAStoppedTransportPressesNothing() throws {
        let bar = Bar()
        let result = bar.press("Stop")
        #expect(result.isSuccess)
        #expect(bar.performed.isEmpty)
        let attempted = try #require(try body(result)["write_attempted"] as? Bool)
        #expect(!attempted)
    }

    @Test("Stop with Play or Record unreadable presses nothing", arguments: ["재생", "녹음"])
    func stopWithAnUnreadableStatePressesNothing(description: String) {
        let bar = Bar(on: ["재생"], unreadable: [description])
        #expect(bar.press("Stop").isNotSent)
        #expect(bar.performed.isEmpty)
    }

    /// Old code sent Stop (which moves a stopped playhead to the start) and the Record toggle blind.
    @Test("play, stop and record send nothing while the transport cannot be read",
          arguments: ["play", "stop", "record"])
    func dispatcherSendsNothingBlind(command: String) async throws {
        let router = ChannelRouter()
        let writers = [ChannelID.mcu, .appleScript, .cgEvent, .coreMIDI].map { MockChannel(id: $0) }
        for writer in writers { await router.register(writer) }
        await router.register(MockChannel(id: .accessibility, failWith: "Control bar Play or Record state could not be read"))
        let result = await TransportDispatcher.handle(
            command: command, params: [:], router: router, cache: StateCache(), sleep: { _ in })
        for writer in writers { #expect(await writer.executedOps.isEmpty) }
        let isError = try #require(result.isError)
        #expect(isError)
        let reply = try #require(sharedJSONObject(sharedToolText(result)))
        let attempted = try #require(reply["write_attempted"] as? Bool)
        #expect(!attempted)
    }

    @Test("an MCU toggle needs a reading from the surface or from the control bar")
    func mcuToggleNeedsAReading() async {
        let transport = MockMCUTransport()
        let channel = MCUChannel(transport: transport, cache: StateCache())
        for operation in ["transport.toggle_cycle", "transport.toggle_metronome"] {
            #expect(await channel.execute(operation: operation, params: ["state_known": "false"]).isNotSent)
        }
        #expect(await transport.sentBytes.isEmpty)
        _ = await channel.execute(operation: "transport.toggle_cycle", params: ["state_known": "true"])
        #expect(!(await transport.sentBytes.isEmpty))
    }
}
