@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// The control bar waits 0.6 s for the control it pressed and then answers an error with `write_attempted`.
/// The end of a recording can take longer, so the transport is read again before that error is passed on.
@Suite("A transport press that lands late")
struct LateTransportPressTests {
    private actor LateChannel: Channel {
        nonisolated let id = ChannelID.accessibility
        private let before: TransportState, after: TransportState
        private let landsAfterReads: Int
        private let writeAttempted: Bool
        private var pressed = false
        private var reads = 0
        private(set) var presses = 0

        init(before: TransportState, after: TransportState, landsAfterReads: Int, writeAttempted: Bool = true) {
            self.before = before
            self.after = after
            self.landsAfterReads = landsAfterReads
            self.writeAttempted = writeAttempted
        }

        func start() async throws {}
        func stop() async {}
        func healthCheck() async -> ChannelHealth { .healthy(detail: "late") }

        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            guard operation == "transport.get_state" else {
                pressed = true
                presses += 1
                return .error(HonestContract.encodeStateC(error: .readbackMismatch, hint: "pressed once", extras: [
                    "button": "Stop", "observed": true, "write_attempted": writeAttempted, "safe_to_retry": false,
                ]))
            }
            if pressed { reads += 1 }
            var state = pressed && reads > landsAfterReads ? after : before
            state.lastUpdated = Date()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return .success(String(decoding: try! encoder.encode(state), as: UTF8.self))
        }
    }

    private static func send(_ command: String, to channel: LateChannel) async throws -> (body: [String: Any], isError: Bool) {
        let router = ChannelRouter()
        await router.register(channel)
        let result = await TransportDispatcher.handle(
            command: command, params: [:], router: router, cache: StateCache(), sleep: { _ in })
        guard case .text(let text, _, _) = try #require(result.content.first) else { return ([:], true) }
        return (try #require(decodedJSONObject(text)), result.isError ?? false)
    }

    private static let recording = TransportState(isPlaying: true, isRecording: true)

    @Test func aStopThatEndsARecordingLateIsAStop() async throws {
        let channel = LateChannel(before: Self.recording, after: TransportState(), landsAfterReads: 4)
        let (body, isError) = try await Self.send("stop", to: channel)
        #expect(!isError)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(body["poll_attempts"] as? Int == 5)
        #expect(body["recording_note"] as? String == TransportDispatcher.recordingLeftBehind)
        #expect(await channel.presses == 1)
    }

    @Test func recordDoesNotInferArmingFromTransportAlone() async throws {
        let channel = LateChannel(before: TransportState(), after: Self.recording, landsAfterReads: 0)
        let (body, isError) = try await Self.send("record", to: channel)
        #expect(!isError)
        #expect(body["recording_note"] as? String == TransportDispatcher.recordingLeftBehind)
        #expect(body["observed_record_arm"] == nil)
        #expect(body["record_arm_note"] as? String == "record arm not readable")
        #expect(body["record_arm_phase"] as? String == "before")
    }

    @Test func recordArmCanSettleAfterTheTransportAndAnUnreadableHeader() async {
        typealias Arm = AccessibilityChannel.ObservedArm
        let before = Arm(document: "a", index: 3, armed: false)
        let after = Arm(document: "a", index: 3, armed: true)
        var readings = Array(repeating: AccessibilityChannel.ArmRead.observed(before), count: 21)
        readings += [.unavailable("header_children"), .observed(after)]
        let result = await TransportDispatcher.recordArmEvidence(before: .observed(before),
            read: { readings.removeFirst() }, sleep: { _ in })
        let change = result["observed_record_arm"] as? [String: Any]
        do {
            let held = change?["after"] as? Bool == true
            #expect(held)
        }
        #expect(result["record_arm_polls"] as? Int == 23)
        #expect(readings.isEmpty)
        for other in [Arm(document: "b", index: 3, armed: true), Arm(document: "a", index: 2, armed: true)] {
            readings = [.observed(other), .observed(after)]
            let refused = await TransportDispatcher.recordArmEvidence(before: .observed(before),
                read: { readings.removeFirst() }, sleep: { _ in })
            #expect(refused["observed_record_arm"] == nil)
            #expect(refused["record_arm_phase"] as? String == "after")
            #expect(readings.count == 1)
        }
    }

    @Test func directHeaderCheckboxReadsIdleAndRecordingLabelsAndRejectsMixedValues() {
        let b = FakeAXRuntimeBuilder()
        let header = b.element(1), box = b.element(2)
        b.setChildren(header, [box])
        b.setRole(box, kAXCheckBoxRole as String)
        let active = AXLocalePolicy.trackRecordEnableRecording.labels
        #expect(active.contains("녹음 중 녹음 활성화"))
        #expect(active.count == 10)
        let idle = [AXLocalePolicy.trackRecordEnableCheckbox.canonical, AXLocalePolicy.trackRecordButton.variants[0]]
        for label in idle + active {
            b.setAttribute(box, kAXDescriptionAttribute as String, label)
            for value in [0, 1, 2] {
                b.setAttribute(box, kAXValueAttribute as String, value)
                switch AccessibilityChannel.headerArm(header, document: "a", index: 3, ax: b.makeAXRuntime()) {
                case .observed(let arm): #expect(value != 2 && arm.armed == (value == 1))
                case .unavailable(let why): #expect(value == 2 && why == "checkbox_value")
                }
            }
        }
    }

    @Test func aStopThatNeverLandsKeepsTheChannelsError() async throws {
        let channel = LateChannel(before: Self.recording, after: TransportState(), landsAfterReads: 100)
        let (body, isError) = try await Self.send("stop", to: channel)
        #expect(isError)
        #expect(body["hint"] as? String == "pressed once")
        #expect(!(try #require(body["safe_to_retry"] as? Bool)))
        #expect(await channel.presses == 1)
    }

    @Test(arguments: ["toggle_metronome", "toggle_cycle"])
    func aToggleThatLandsLateIsAToggle(command: String) async throws {
        func state(_ on: Bool) -> TransportState {
            TransportState(isCycleEnabled: on, observedCycleEnabled: on, isMetronomeEnabled: on)
        }
        let (body, isError) = try await Self.send(
            command, to: LateChannel(before: state(false), after: state(true), landsAfterReads: 4))
        #expect(!isError)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(try #require(body["observed_enabled"] as? Bool))

        let never = try await Self.send(
            command, to: LateChannel(before: state(false), after: state(true), landsAfterReads: 100))
        #expect(never.isError)
        #expect(never.body["hint"] as? String == "pressed once")
    }

    /// Nothing was pressed, so there is nothing to wait for.
    @Test func anErrorBeforeThePressIsPassedOn() async throws {
        let channel = LateChannel(
            before: Self.recording, after: TransportState(), landsAfterReads: 0, writeAttempted: false)
        let (body, isError) = try await Self.send("stop", to: channel)
        #expect(isError)
        #expect(body["state"] as? String == "C")
    }
}
