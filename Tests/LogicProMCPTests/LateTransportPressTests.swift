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
            let state = pressed && reads > landsAfterReads ? after : before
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
    }

    @Test func recordArmCanSettleAfterTheTransportAndAnUnreadableHeader() async {
        typealias Arm = AccessibilityChannel.ObservedArm
        let before = Arm(document: "a", index: 3, armed: false)
        let after = Arm(document: "a", index: 3, armed: true)
        var readings: [Arm?] = [before, nil, after]
        let changed = await TransportDispatcher.recordArmChange(from: before, read: { readings.removeFirst() }, sleep: { _ in })
        do {
            let held = changed?.armed == true
            #expect(held)
        }
        #expect(readings.isEmpty)
        for other in [Arm(document: "b", index: 3, armed: true), Arm(document: "a", index: 2, armed: true)] {
            readings = [other, after]
            let refused = await TransportDispatcher.recordArmChange(from: before, read: { readings.removeFirst() }, sleep: { _ in })
            #expect(refused == nil)
            #expect(readings.count == 1)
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
