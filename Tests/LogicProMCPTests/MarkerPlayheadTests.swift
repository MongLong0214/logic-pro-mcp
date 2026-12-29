import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// `create_marker` and `rename_marker` against the marker model measured on Logic 13.0: a new marker
/// goes to the bar nearest to the playhead, and a name can be written to the marker under the playhead.
@Suite struct MarkerPlayheadTests {
    private actor Logic: Channel {
        nonisolated let id: ChannelID = .accessibility
        private var markers: [(bar: Int, name: String?)]
        private var head: (bar: Int, beat: Int)
        private let playing: Bool
        /// What goes wrong: the write is refused, or it lands on the first marker.
        private let fault: Fault
        private(set) var operations: [String] = []

        enum Fault { case none, writeRefused, writesFirstMarker, playheadStuckAfterWrite }

        init(_ markers: [(bar: Int, name: String?)], playhead: (bar: Int, beat: Int), playing: Bool = false,
             fault: Fault = .none) {
            self.markers = markers
            head = playhead
            self.playing = playing
            self.fault = fault
        }

        var listed: [String] { list().map { "\($0.name)@\($0.position)" } }
        var playhead: String { "\(head.bar).\(head.beat)" }

        private func list() -> [MarkerState] {
            markers.enumerated().map { index, marker in
                MarkerState(id: index, name: marker.name ?? "Marker \(index + 1)",
                            position: "\(marker.bar).1.1.1", positionSource: .parser)
            }
        }

        private func transport() -> TransportState {
            var state = TransportState()
            state.lastUpdated = Date()
            state.isPlaying = playing
            state.positionReadback = TransportPositionReadback(value: playhead, observedComponents: [.bar, .beat])
            return state
        }

        func start() async throws {}
        func stop() async {}
        func healthCheck() async -> ChannelHealth { .healthy(detail: "marker model") }

        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            operations.append(operation)
            switch operation {
            case "nav.open_marker_list":
                return .success(HonestContract.encodeStateA(extras: ["already_open": true]))
            case "nav.get_markers":
                return .success(encodeJSON(list()))
            case "transport.get_state":
                // The channel's own encoder: `encodeJSON` writes fractional seconds, which the
                // dispatcher's decoder reads on macOS 26 but not on the CI's older macOS.
                return AccessibilityChannel.encodeResult(transport())
            case "transport.goto_position":
                if fault == .playheadStuckAfterWrite, operations.contains("written") {
                    return .error("the playhead did not move")
                }
                let parts = (params["position"] ?? "").split(separator: ".").compactMap { Int($0) }
                head = (parts[0], parts[1])
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable))
            case "nav.create_marker":
                if params["to_be_named"] == "true", playing {
                    return .error(HonestContract.encodeStateC(error: .readbackUnavailable, hint: "no marker", extras: [
                        "name_write_failure_stage": "transport_running", "write_attempted": false, "marker_may_exist": false,
                    ]))
                }
                let bar = head.beat >= 3 ? head.bar + 1 : head.bar
                markers.append((bar, nil))
                markers.sort { $0.bar < $1.bar }
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable, extras: ["operation": "nav.create_marker"]))
            case "nav.rename_marker":
                let index = Int(params["index"] ?? "") ?? -1
                guard AccessibilityChannel.playheadIsInside(marker: index, of: list(), transport: transport()),
                      fault != .writeRefused else {
                    let inside = AccessibilityChannel.playheadIsInside(marker: index, of: list(), transport: transport())
                    return .error(HonestContract.encodeStateC(error: .readbackUnavailable, hint: "nothing written", extras: [
                        "name_write_failure_stage": inside ? "editor_value" : "target_unproved",
                        "target_position": list()[index].position, "write_attempted": false,
                    ]))
                }
                operations.append("written")
                markers[fault == .writesFirstMarker ? 0 : index].name = params["name"]
                return .success(HonestContract.encodeStateA(extras: ["write_attempted": true]))
            default:
                return .error("unexpected operation: \(operation)")
            }
        }
    }

    private func call(_ command: String, _ params: [String: Value], on logic: Logic) async throws -> [String: Any] {
        let router = ChannelRouter()
        await router.register(logic)
        let result = await NavigateDispatcher.handle(
            command: command, params: params, router: router, cache: StateCache())
        return try #require(sharedJSONObject(sharedToolText(result)))
    }

    /// Measured: made at 98 with the playhead at 97.3, a name written at once went to the marker at 94.
    @Test func aMarkerMadeAheadOfThePlayheadIsNamedAndThePlayheadPutBack() async throws {
        let logic = Logic([(1, nil), (94, nil)], playhead: (97, 3))
        let body = try await call("create_marker", ["name": .string("Bridge")], on: logic)
        #expect(body["state"] as? String == "A")
        #expect(body["observed_marker_position"] as? String == "98.1.1.1")
        #expect(try #require(body["playhead_restored"] as? Bool))
        #expect(body["playhead_restored_to"] as? String == "beat", "the control bar showed nothing finer")
        #expect(await logic.listed == ["Marker 1@1.1.1.1", "Marker 2@94.1.1.1", "Bridge@98.1.1.1"])
        #expect(await logic.playhead == "97.3")
    }

    /// Automatic names after the new marker are renumbered, which is no change of those markers.
    @Test func aMarkerMadeUnderThePlayheadIsNamedWithoutMovingIt() async throws {
        let logic = Logic([(1, nil), (9, "Verse"), (40, nil)], playhead: (20, 1))
        let body = try await call("create_marker", ["name": .string("Bridge")], on: logic)
        #expect(body["state"] as? String == "A")
        #expect(body["changed_markers"] == nil)
        #expect(await logic.listed == ["Marker 1@1.1.1.1", "Verse@9.1.1.1", "Bridge@20.1.1.1", "Marker 4@40.1.1.1"])
        #expect(await !logic.operations.contains("transport.goto_position"))
    }

    @Test(arguments: [(40, 1), (40, 2), (39, 4)])
    func aBarThatHasAMarkerGetsNoSecondOne(bar: Int, beat: Int) async throws {
        let logic = Logic([(1, nil), (40, "Chorus")], playhead: (bar, beat))
        let body = try await call("create_marker", ["name": .string("Bridge")], on: logic)
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "marker_already_exists")
        #expect(body["existing_marker_name"] as? String == "Chorus")
        #expect(body["existing_marker_position"] as? String == "40.1.1.1")
        let hint = try #require(body["hint"] as? String)
        let betweenBars = hint.contains("between two bars")
        if beat == 1 {
            #expect(!betweenBars, "on the first beat the bar is known")
        } else {
            #expect(betweenBars, "past the first beat the bar is not known")
        }
        #expect(await !logic.operations.contains("nav.create_marker"))
    }

    /// The text below the first line would become the marker's notes.
    @Test(arguments: ["Verse\nsoft", "Verse\rsoft", "Verse\u{2028}soft", "Verse\u{2029}soft"])
    func aNameOfTwoLinesIsRefusedBeforeAnythingIsOpened(name: String) async throws {
        let logic = Logic([(1, nil)], playhead: (20, 1))
        let created = try await call("create_marker", ["name": .string(name)], on: logic)
        #expect(created["error"] as? String == "invalid_params")
        let renamed = try await call("rename_marker", ["index": .int(0), "name": .string(name)], on: logic)
        #expect(renamed["error"] as? String == "invalid_params")
        #expect(await logic.operations.isEmpty)
    }

    @Test func duringPlaybackAMarkerIsMadeOnlyWithoutAName() async throws {
        let logic = Logic([(1, nil)], playhead: (20, 1), playing: true)
        let named = try await call("create_marker", ["name": .string("Bridge")], on: logic)
        #expect(named["state"] as? String == "C")
        #expect(!(try #require(named["marker_may_exist"] as? Bool)))
        #expect(await logic.listed == ["Marker 1@1.1.1.1"])
        let plain = try await call("create_marker", [:], on: logic)
        #expect(plain["state"] as? String == "A")
        #expect(await logic.listed == ["Marker 1@1.1.1.1", "Marker 2@20.1.1.1"])
        #expect(await !logic.operations.contains("transport.goto_position"))
    }

    @Test func duringPlaybackNothingIsRenamed() async throws {
        let logic = Logic([(1, nil), (9, nil)], playhead: (9, 1), playing: true)
        let body = try await call("rename_marker", ["index": .int(1), "name": .string("Verse")], on: logic)
        #expect(body["state"] as? String == "C")
        #expect(await logic.listed == ["Marker 1@1.1.1.1", "Marker 2@9.1.1.1"])
        #expect(await !logic.operations.contains("transport.goto_position"))
    }

    @Test func thePlayheadIsPutBackWhenTheWriteFails() async throws {
        let logic = Logic([(1, nil), (9, nil)], playhead: (30, 2), fault: .writeRefused)
        let body = try await call("rename_marker", ["index": .int(0), "name": .string("Verse")], on: logic)
        #expect(body["state"] as? String == "C")
        #expect(body["name_write_failure_stage"] as? String == "editor_value")
        #expect(try #require(body["playhead_restored"] as? Bool))
        #expect(await logic.playhead == "30.2")
    }

    @Test func aPlayheadThatCannotBePutBackIsReportedWithItsPosition() async throws {
        let logic = Logic([(1, nil), (9, nil)], playhead: (30, 2), fault: .playheadStuckAfterWrite)
        let body = try await call("rename_marker", ["index": .int(0), "name": .string("Verse")], on: logic)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["playhead_restored"] as? Bool)))
        #expect(body["playhead_position"] as? String == "1.1")
    }

    /// A name that landed on another marker is never State A, and the answer says which and what it was.
    @Test func aNameThatWentToAnotherMarkerIsReported() async throws {
        let logic = Logic([(1, "Intro"), (9, nil)], playhead: (20, 1), fault: .writesFirstMarker)
        let body = try await call("create_marker", ["name": .string("Bridge")], on: logic)
        #expect(body["state"] as? String == "B")
        let changed = try #require(body["changed_markers"] as? [[String: Any]])
        #expect(changed.count == 1)
        #expect(changed.first?["name_before"] as? String == "Intro")
        #expect(changed.first?["position_before"] as? String == "1.1.1.1")
        #expect(!(try #require(body["safe_to_retry"] as? Bool)))
    }
}
