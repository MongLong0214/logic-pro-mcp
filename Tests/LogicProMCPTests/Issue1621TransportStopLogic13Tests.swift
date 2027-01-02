@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #1621. Two defects measured on Logic Pro 13 (ko-KR), 2026-11-28.
//
// 1. `transport.stop` through Accessibility pressed the Play checkbox. On Logic 13 that press,
//    made while playing, restarts playback from the start position and Play stays on (bar 15 went
//    to bar 12 and the playhead kept moving, AXValue stayed 1). The Stop button is a separate
//    AXButton, identifier `controlBar/stopButton`, described `정지   0` while playing. Pressed
//    while playing it stopped the transport at once and held the playhead; pressed while stopped
//    it is Go to Beginning and moved the playhead to bar 1.
// 2. `transport.pause` refuses with `tempo_unreadable` when the Control Bar display is Beats, where
//    the tempo is not shown. That stays a refusal before any write; the reply now says why and what
//    to change.
//
// The fakes below model those measurements. Nothing reads a clock or a running Logic.

/// A control bar as Logic 13 exposes it: a Play checkbox, a Record checkbox, and a Stop AXButton.
/// Pressing Play while playing leaves it on and restarts (counted); pressing Stop while playing
/// turns Play off; pressing Stop while stopped is Go to Beginning (counted, Play stays off).
private final class Logic13Bar: @unchecked Sendable {
    enum StopBehavior {
        /// Logic 13 as measured.
        case stops
        /// The press is delivered and Play never reads off.
        case ignored
    }

    private let lock = NSLock()
    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let play: AXUIElement
    let stop: AXUIElement?
    private(set) var playPresses = 0
    private(set) var stopPresses = 0
    private(set) var restarts = 0
    private(set) var goToBeginnings = 0
    private var playing: Bool
    private let stopBehavior: StopBehavior
    private let identifierReadFails: Bool

    init(playing: Bool, withStopButton: Bool = true, stopBehavior: StopBehavior = .stops,
         identifierReadFails: Bool = false, duplicateStopButton: Bool = false) {
        self.identifierReadFails = identifierReadFails
        self.playing = playing
        self.stopBehavior = stopBehavior
        app = builder.element(16_210)
        let window = builder.element(16_211)
        let controlBar = builder.element(16_212)
        play = builder.element(16_213)
        let record = builder.element(16_214)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setChildren(window, [controlBar])
        builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
        var children = [play, record]
        for (checkbox, title, on) in [(play, "Play", playing), (record, "Record", false)] {
            builder.setAttribute(checkbox, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            builder.setAttribute(checkbox, kAXTitleAttribute as String, title)
            builder.setAttribute(checkbox, kAXValueAttribute as String, NSNumber(value: on))
        }
        if withStopButton {
            let stop = builder.element(16_215)
            builder.setAttribute(stop, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(stop, kAXIdentifierAttribute as String, "controlBar/stopButton")
            // The description is not what finds it: it reads `Stop` while playing and
            // `Go to Beginning` when stopped, in the language of the Logic.
            builder.setAttribute(stop, kAXDescriptionAttribute as String, playing ? "Stop   0" : "Go to Beginning   ↩")
            children.append(stop)
            if duplicateStopButton {
                let twin = builder.element(16_216)
                builder.setAttribute(twin, kAXRoleAttribute as String, kAXButtonRole as String)
                builder.setAttribute(twin, kAXIdentifierAttribute as String, "controlBar/stopButton")
                children.append(twin)
            }
            self.stop = stop
        } else {
            stop = nil
        }
        builder.setChildren(controlBar, children)
    }

    var isPlaying: Bool {
        lock.lock(); defer { lock.unlock() }
        return playing
    }

    private func publish() {
        builder.setAttribute(play, kAXValueAttribute as String, NSNumber(value: playing))
    }

    func runtime() -> AXLogicProElements.Runtime {
        let failing = identifierReadFails ? stop : nil
        return builder.makeLogicRuntime(
            appElement: app,
            attributeValueResultHandler: { element, attribute in
                if let failing, element == failing, attribute == kAXIdentifierAttribute as String {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            },
            setAttributeHandler: nil,
            performActionHandler: { [self] element, action in
                guard action == kAXPressAction as String else { return false }
                lock.lock(); defer { lock.unlock() }
                if element == play {
                    playPresses += 1
                    // Measured: Play pressed while playing restarts and stays on. From stopped it plays.
                    if playing { restarts += 1 } else { playing = true }
                    publish()
                    return true
                }
                if let stop, element == stop {
                    stopPresses += 1
                    if playing {
                        if stopBehavior == .stops { playing = false }
                    } else {
                        goToBeginnings += 1
                    }
                    publish()
                    return true
                }
                return false
            }
        )
    }

    func router() async -> ChannelRouter {
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true },
            isLogicProRunning: { true },
            hasVisibleWindow: { true },
            logicRuntime: runtime())))
        return router
    }
}

private func issue1621Object(_ raw: String) -> [String: Any]? {
    guard let data = raw.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

@Suite("Issue #1621 - Logic 13 transport stop and pause")
struct Issue1621TransportStopLogic13Tests {
    // MARK: Stop

    @Test("Accessibility stop presses the Stop button, never the Play checkbox, and Play reads off")
    func stopPressesTheStopButtonWhilePlaying() async throws {
        // Mutation killed: the Stop path back on `setControlBarCheckboxValue(Play, desired: false)`,
        // which restarts playback and leaves Play on (the reply was readback_mismatch, axpress).
        let bar = Logic13Bar(playing: true)
        let router = await bar.router()

        let result = await router.route(operation: "transport.stop", params: [:])

        #expect(result.isSuccess, "\(result.message)")
        let envelope = try #require(issue1621Object(result.message))
        #expect(envelope["state"] as? String == "A")
        #expect(envelope["button"] as? String == "Stop")
        let observedOff = try #require(envelope["observed"] as? Bool)
        #expect(!observedOff)
        #expect(bar.playPresses == 0, "the Play checkbox was pressed while playing: playback restarted")
        #expect(bar.restarts == 0)
        #expect(bar.stopPresses == 1)
        #expect(!bar.isPlaying)
    }

    @Test("Accessibility stop on a stopped transport presses nothing: the Stop button is Go to Beginning")
    func stopWhileStoppedDoesNotMoveThePlayhead() async throws {
        // Mutation killed: pressing the Stop button without reading Play first (the playhead
        // went to bar 1 on a stopped transport).
        let bar = Logic13Bar(playing: false)
        let router = await bar.router()

        let result = await router.route(operation: "transport.stop", params: [:])

        #expect(result.isSuccess, "\(result.message)")
        let envelope = try #require(issue1621Object(result.message))
        #expect(envelope["state"] as? String == "A")
        #expect(envelope["action"] as? String == "no-op")
        #expect(bar.stopPresses == 0)
        #expect(bar.goToBeginnings == 0)
        #expect(bar.playPresses == 0)
    }

    @Test("A Stop press after which Play still reads on is State C readback_mismatch, pressed once")
    func stopThatDoesNotTakeIsNotCalledStopped() async throws {
        let bar = Logic13Bar(playing: true, stopBehavior: .ignored)
        let router = await bar.router()

        let result = await router.route(operation: "transport.stop", params: [:])

        #expect(!result.isSuccess)
        let envelope = try #require(issue1621Object(result.message))
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["error"] as? String == "readback_mismatch")
        let observedOn = try #require(envelope["observed"] as? Bool)
        #expect(observedOn)
        let safeToRetry = try #require(envelope["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(bar.stopPresses == 1)
        #expect(bar.playPresses == 0, "a failed Stop must not fall back to pressing Play")
    }

    @Test("A control bar with no Stop button presses nothing: Play would restart playback")
    func stopWithoutAStopButtonPressesNothing() async throws {
        let bar = Logic13Bar(playing: true, withStopButton: false)
        let router = await bar.router()
        _ = await router.route(operation: "transport.stop", params: [:])
        #expect(bar.stopPresses == 0)
        #expect(bar.playPresses == 0)
        #expect(bar.isPlaying)
    }

    @Test("A Stop identifier read that fails presses nothing and refuses; it does not fall back to Play")
    func stopWithUnreadableIdentifierRefusesWithoutPressing() async throws {
        let bar = Logic13Bar(playing: true, identifierReadFails: true)
        let router = await bar.router()

        let result = await router.route(operation: "transport.stop", params: [:])

        #expect(!result.isSuccess)
        let envelope = try #require(issue1621Object(result.message))
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["error"] as? String == "element_not_found")
        let attempted = try #require(envelope["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(bar.playPresses == 0, "the Play checkbox was pressed: playback restarts on Logic 13")
        #expect(bar.stopPresses == 0)
        #expect(bar.isPlaying)
    }

    @Test("A duplicated Stop identifier presses nothing and refuses; it does not fall back to Play")
    func stopWithDuplicateIdentifierRefusesWithoutPressing() async throws {
        let bar = Logic13Bar(playing: true, duplicateStopButton: true)
        let router = await bar.router()

        let result = await router.route(operation: "transport.stop", params: [:])

        #expect(!result.isSuccess)
        let envelope = try #require(issue1621Object(result.message))
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["error"] as? String == "element_not_found")
        let attempted = try #require(envelope["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(bar.playPresses == 0)
        #expect(bar.stopPresses == 0)
        #expect(bar.isPlaying)
    }

    // MARK: Pause with the tempo unreadable

    private actor Readings: Channel {
        nonisolated let id: ChannelID
        var states: [TransportState]
        var executed: [String] = []

        let onRead: @Sendable (TransportState) async -> Void
        init(id: ChannelID, states: [TransportState] = [],
             onRead: @escaping @Sendable (TransportState) async -> Void = { _ in }) {
            self.onRead = onRead
            self.id = id
            self.states = states
        }

        func start() async throws {}
        func stop() async {}

        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            executed.append(operation)
            switch operation {
            case "transport.get_state":
                guard !states.isEmpty else { return .error("no more readings") }
                await onRead(states[0])
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                return .success(String(decoding: try! encoder.encode(states.removeFirst()), as: UTF8.self))
            case "transport.get_tempo":
                return .error("tempo slider not found, so the tempo was not read")
            default:
                return .success("{\"sent\":true}")
            }
        }

        func healthCheck() async -> ChannelHealth { .healthy(detail: "fake") }
    }

    @Test func alreadyStoppedSummaryUsesOnlyObservedDisplays() async throws {
        for tempo: Double? in [nil, 120] {
            var state = TransportState(lastUpdated: Date())
            state.observedTempo = tempo
            let router = ChannelRouter()
            await router.register(Readings(id: .accessibility, states: [state]))
            let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router,
                cache: StateCache(), sleep: { _ in })
            let body = try #require(issue1621Object(sharedToolText(result)))
            let summary = try #require(body["observed_after"] as? [String: Any])
            #expect(summary["position"] == nil)
            #expect(summary["tempo"] as? Double == tempo)
        }
    }

    @Test("A concurrent poll on every observation cannot suppress or repeat Stop")
    func stopDuringResourcePolling() async throws {
        let cache = StateCache(), router = ChannelRouter()
        let playing = TransportState(isPlaying: true, position: "1.1.1.1", lastUpdated: Date())
        let stopped = TransportState(isPlaying: false, position: "1.1.1.1", lastUpdated: Date())
        let channel = Readings(id: .accessibility, states: [playing, playing, stopped, stopped],
            onRead: { await cache.updateTransport($0) })
        await router.register(channel)
        let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router,
            cache: cache, sleep: { _ in })
        let calls = await channel.executed
        #expect(calls.filter { $0 == "transport.stop" }.count == 1)
        #expect(calls.filter { $0 == "transport.get_state" }.count == 4)
        let envelope = try #require(issue1621Object(sharedToolText(result)))
        #expect(envelope["observed_position"] == nil)
        #expect(envelope["state"] as? String == "A")
    }

    @Test("An unread Play or Record must not send a blind MCU Stop", arguments: [16_213, 16_214])
    func unreadStopCannotFallThrough(_ checkbox: Int) async {
        let bar = Logic13Bar(playing: false)
        bar.builder.setAttribute(bar.builder.element(checkbox), "AXValue", NSNumber(value: 2))
        let router = await bar.router()
        let mcu = MockChannel(id: .mcu)
        await router.register(mcu)
        _ = await TransportDispatcher.handle(command: "stop", params: [:], router: router,
            cache: StateCache(), sleep: { _ in })
        #expect(bar.stopPresses == 0)
        #expect(bar.goToBeginnings == 0)
        #expect(await mcu.executedOps.isEmpty)
    }

    @Test("Stop distinguishes an unread pre-read from a changed project", arguments: [false, true])
    func stopProjectBoundary(_ changed: Bool) async throws {
        let cache = StateCache(), router = ChannelRouter()
        let playing = TransportState(isPlaying: true, position: "1.1.1.1", lastUpdated: Date())
        let channel = Readings(id: .accessibility, states: changed ? [playing] : [],
            onRead: { _ in await cache.advanceProjectEpoch() })
        await router.register(channel)
        let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router,
            cache: cache, sleep: { _ in })
        let calls = await channel.executed
        #expect(calls.filter { $0 == "transport.stop" }.count == (changed ? 0 : 1))
        let envelope = try #require(issue1621Object(sharedToolText(result)))
        if !changed { #expect(envelope["unread"] as? [String] == ["transport_pre_read_unavailable"]) }
    }

    @Test("Beats display with the tempo unreadable refuses pause with zero writes and names the display mode")
    func pauseInBeatsRefusesBeforeAnyWrite() async throws {
        let ticks: [TransportPositionComponent] = [.bar, .beat, .subdivision, .tick]
        func reading(_ position: String) -> TransportState {
            TransportState(
                isPlaying: true, position: position,
                positionReadback: TransportPositionReadback(value: position, observedComponents: ticks),
                lastUpdated: Date()
            )
        }
        let router = ChannelRouter()
        let write = Readings(id: .cgEvent)
        let read = Readings(id: .accessibility, states: [reading("13.3.4.58"), reading("13.3.4.189")])
        await router.register(write)
        await router.register(read)

        let result = await TransportDispatcher.handle(
            command: "pause", params: [:], router: router, cache: StateCache(), sleep: { _ in }
        )

        let envelope = try #require(issue1621Object(sharedToolText(result)))
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["error"] as? String == "readback_unavailable")
        #expect(envelope["reason"] as? String == "tempo_unreadable")
        let writeAttempted = try #require(envelope["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(await write.executed.isEmpty)
        let hint = try #require(envelope["hint"] as? String)
        #expect(hint.contains("display mode"), "\(hint)")
        #expect(hint.contains("switch the Control Bar display"), "\(hint)")
    }
}
