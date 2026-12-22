@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// A cached value may neither prove a result nor choose a target: a write is confirmed by the thing
// that was written, and a name is looked up in what Logic shows now.

/// Hands out one reading per call and then repeats the last one.
private final class ScriptedTrackNames: @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [[Int: String]?]

    init(_ readings: [[Int: String]?]) { self.readings = readings }

    func next() -> [Int: String]? {
        lock.lock()
        defer { lock.unlock() }
        return readings.count > 1 ? readings.removeFirst() : readings[0]
    }
}

/// The Marker List as Logic 12.2 and later show it: no rows while it is closed.
private actor ClosedMarkerListChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private let markers: [MarkerState]
    private var isOpen = false
    var executedOps: [(String, [String: String])] = []

    init(markers: [MarkerState]) { self.markers = markers }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executedOps.append((operation, params))
        switch operation {
        case "nav.get_markers":
            guard isOpen else {
                return .error(HonestContract.encodeStateC(
                    error: .elementNotFound, extras: ["reason": "marker_list_not_open"]
                ))
            }
            return .success(sharedMarkersJSON(markers))
        case "nav.open_marker_list":
            isOpen = true
            return .success(HonestContract.encodeStateA(extras: ["already_open": false]))
        case "nav.release_marker_list":
            isOpen = false
            return .success(HonestContract.encodeStateA(extras: ["marker_list_closed": true]))
        default:
            return .success(HonestContract.encodeStateA(extras: ["operation": operation]))
        }
    }

    func healthCheck() async -> ChannelHealth { .healthy(detail: "closed marker list") }
}

/// One attribute of one element that fails a set number of times, then answers.
final class FlakyRead: @unchecked Sendable {
    enum Target: CaseIterable, Sendable { case name, project }

    private let lock = NSLock()
    private let element: AXUIElement
    private let attribute: String
    private var left: Int
    private(set) var failures = 0

    init(element: AXUIElement, attribute: String, times: Int) {
        self.element = element
        self.attribute = attribute
        left = times
    }

    /// Both read paths of the fake runtime ask; only the one the product uses counts and fails.
    func fails(_ asked: AXUIElement, _ name: String, counting: Bool) -> Bool {
        guard counting, name == attribute, CFEqual(asked, element) else { return false }
        return lock.withLock {
            guard left > 0 else { return false }
            left -= 1
            failures += 1
            return true
        }
    }
}

@Suite("Cached state is not proof")
struct CachedStateProofTests {
    // MARK: - Master fader

    @Test func ninthTrackEchoDoesNotConfirmAMasterWrite() async throws {
        let cache = StateCache()
        let channel = MCUChannel(transport: MockMCUTransport(), cache: cache)
        // Bank 1, strip 0: the ninth track (index 8).
        let parser = MCUFeedbackParser(cache: cache)
        await parser.setBankOffsetProvider { 1 }
        let raw = UInt16(0.5 * 16383.0)
        let echoes = Task.detached(priority: .high) {
            while !Task.isCancelled {
                await parser.handle(.pitchBend(channel: 0, value: raw))
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        defer { echoes.cancel() }

        let result = await channel.execute(operation: "mixer.set_master_volume", params: ["volume": "0.5"])

        let body = try #require(sharedJSONObject(result.message))
        #expect(body["state"] as? String == "B", "another track's echo says nothing about the master")
        #expect(body["observed"] is NSNull)
        #expect(await cache.getFaderEchoSnapshot(strip: 8).updatedAt != nil, "the ninth track did echo")
    }

    @Test func masterEchoDoesNotOverwriteTheNinthTracksVolume() async throws {
        let cache = StateCache()
        await cache.updateFader(strip: 8, volume: 0.25)

        await MCUFeedbackParser(cache: cache).handle(.pitchBend(channel: 8, value: 16383))

        #expect(await cache.getFaderEchoSnapshot(strip: 8).volume == 0.25)
        #expect(await cache.getMasterFaderEchoSnapshot().volume == 1.0)
    }

    /// Sends each master write to `echo` and feeds its answer back as Logic's channel 8 echo.
    private func setMaster(_ value: Double, echo: @escaping @Sendable (UInt16) -> UInt16) async throws -> (body: [String: Any], sends: Int) {
        let transport = MockMCUTransport()
        let channel = MCUChannel(transport: transport, cache: StateCache())
        let echoes = Task.detached(priority: .high) {
            while !Task.isCancelled {
                if let last = await transport.sentBytes.last(where: { $0.count == 3 && $0[0] == 0xE8 }) {
                    await channel.handleFeedback(.pitchBend(channel: 8, value: echo(UInt16(last[2]) << 7 | UInt16(last[1]))))
                }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        defer { echoes.cancel() }
        let result = await channel.execute(operation: "mixer.set_master_volume", params: ["volume": "\(value)"])
        let sends = await transport.sentBytes.filter { $0.first == 0xE8 }.count
        return (try #require(sharedJSONObject(result.message)), sends)
    }

    /// Two echoes Logic 13.0 sent on 2026-12-22, on v3.22.1 and on this branch alike.
    @Test(arguments: [(0.7, 11447), (0.4, 6546)] as [(Double, UInt16)])
    func logicsOwnGridEchoConfirmsTheMaster(value: Double, echo: UInt16) async throws {
        let outcome = try await setMaster(value) { _ in echo }
        #expect(outcome.body["state"] as? String == "A")
        #expect(outcome.sends == 1)
    }

    @Test func aMasterThatLandsAStepShortIsMovedAgain() async throws {
        // Two raw steps short, whatever is sent.
        let outcome = try await setMaster(0.7) { $0 - 90 }
        #expect(outcome.body["state"] as? String == "A")
        #expect(outcome.sends > 1)
    }

    @Test func aMasterEchoFarFromTheRequestIsAMismatch() async throws {
        let outcome = try await setMaster(0.7) { _ in 4000 }
        #expect(outcome.body["state"] as? String == "B")
        #expect(outcome.body["reason"] as? String == "readback_mismatch")
        #expect(outcome.sends == 1)
    }

    // MARK: - Tracks chosen by name

    private func cachedTracks() async -> StateCache {
        let cache = StateCache()
        await cache.updateTracks([
            TrackState(id: 0, name: "Kick", type: .audio),
            TrackState(id: 1, name: "Vox", type: .audio),
            TrackState(id: 2, name: "Bass", type: .audio),
        ])
        return cache
    }

    @Test func selectByNameFollowsTheTrackPastAStaleCache() async throws {
        let router = ChannelRouter()
        let mcu = VerifiedSelectMockChannel(id: .mcu)
        await router.register(mcu)

        let result = await TrackDispatcher.handle(
            command: "select", params: ["name": .string("Vox")], router: router,
            cache: await cachedTracks(),
            liveTrackNames: sharedLiveTrackNames([0: "Kick", 1: "Bass", 2: "Vox"])
        )

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "A")
        #expect(await mcu.executedOps.map { $0.1 } == [["index": "2"]])
    }

    @Test func selectByNameSendsNothingWhenTheHeadersCannotBeRead() async throws {
        let router = ChannelRouter()
        let mcu = VerifiedSelectMockChannel(id: .mcu)
        await router.register(mcu)

        let result = await TrackDispatcher.handle(
            command: "select", params: ["name": .string("Vox")], router: router,
            cache: await cachedTracks(), liveTrackNames: { nil }
        )

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "readback_unavailable")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(await mcu.executedOps.isEmpty)
    }

    @Test func selectByNameIsNotVerifiedWhenTheRowChangedUnderIt() async throws {
        let router = ChannelRouter()
        await router.register(VerifiedSelectMockChannel(id: .mcu))
        let names = ScriptedTrackNames([[0: "Kick", 1: "Vox"], [0: "Vox", 1: "Kick"]])

        let result = await TrackDispatcher.handle(
            command: "select", params: ["name": .string("Vox")], router: router,
            cache: StateCache(), liveTrackNames: { names.next() }
        )

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "B")
        #expect(body["reason"] as? String == "readback_mismatch")
        #expect(body["observed_track_name"] as? String == "Kick")
    }

    @Test(arguments: ["delete", "duplicate"])
    func aRowThatChangedDuringTheSelectIsNotActedOn(command: String) async throws {
        let router = ChannelRouter()
        let mcu = VerifiedSelectMockChannel(id: .mcu)
        let keyCmd = MockChannel(id: .midiKeyCommands)
        await router.register(mcu)
        await router.register(keyCmd)
        // The name is right when the caller's index is checked, and wrong once the row is selected.
        let names = ScriptedTrackNames([[0: "Kick", 1: "Vox"], [0: "Vox", 1: "Kick"]])

        let result = await TrackDispatcher.handle(
            command: command, params: ["index": .int(1), "expected_name": .string("Vox")],
            router: router, cache: StateCache(), liveTrackNames: { names.next() }
        )

        #expect(try #require(result.isError))
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(!(try #require(body["target_mutation_attempted"] as? Bool)))
        #expect(await mcu.executedOps.map { $0.0 } == ["track.select"])
        #expect(await keyCmd.executedOps.isEmpty, "\(command) would have hit the track that moved in")
    }

    // MARK: - Markers

    @Test func gotoMarkerSaysWhatToDoWhenLogicRefusesTheMenuPress() async throws {
        let router = ChannelRouter()
        await router.register(MockChannel(id: .accessibility, failWith: HonestContract.encodeStateC(
            error: .elementNotFound, extras: ["menu_press_error": "AXEnabled is false"]
        )))

        let result = await NavigateDispatcher.handle(
            command: "goto_marker", params: ["name": .string("Verse")], router: router, cache: StateCache()
        )

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["error"] as? String == "readback_unavailable")
        let hint = try #require(body["hint"] as? String)
        #expect(hint.contains("Open the Marker List once"))
        #expect(hint.contains("bring Logic Pro to the front"))
    }

    @Test(arguments: [["name": Value.string("Verse")], ["index": Value.int(0)]])
    func gotoMarkerUsesTheListedPositionNotTheCachedOne(params: [String: Value]) async throws {
        let router = ChannelRouter()
        let ax = ClosedMarkerListChannel(markers: [MarkerState(id: 0, name: "Verse", position: "9.1.1.1")])
        await router.register(ax)
        let cache = StateCache()
        await cache.updateMarkers([MarkerState(id: 0, name: "Verse", position: "5.1.1.1")])

        _ = await NavigateDispatcher.handle(command: "goto_marker", params: params, router: router, cache: cache)

        let ops = await ax.executedOps
        #expect(ops.filter { $0.0 == "transport.goto_position" }.map { $0.1 } == [["position": "9.1.1.1"]])
        let names = ops.map { $0.0 }
        let released = try #require(names.firstIndex(of: "nav.release_marker_list"))
        let moved = try #require(names.firstIndex(of: "transport.goto_position"))
        #expect(released < moved, "the list this request opened is closed before the playhead moves")
    }

    private func goToMarker(
        _ name: String, among markers: [MarkerState]
    ) async -> (body: [String: Any], positions: [String]) {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility, successByOperation: ["nav.get_markers": sharedMarkersJSON(markers)])
        await router.register(ax)
        let result = await NavigateDispatcher.handle(
            command: "goto_marker", params: ["name": .string(name)], router: router, cache: StateCache()
        )
        let positions = await ax.executedOps.compactMap { $0.1["position"] }
        return (sharedJSONObject(sharedToolText(result)) ?? [:], positions)
    }

    @Test func gotoMarkerPrefersTheExactNameOverALongerOne() async {
        let outcome = await goToMarker("Verse", among: [
            MarkerState(id: 0, name: "Verse 2", position: "17.1.1.1"),
            MarkerState(id: 1, name: "Verse", position: "9.1.1.1"),
        ])
        #expect(outcome.positions == ["9.1.1.1"])
    }

    @Test(arguments: [["Verse 1", "Verse 2"], ["Verse", "Verse"]])
    func gotoMarkerRefusesANameSeveralMarkersMatch(names: [String]) async throws {
        let outcome = await goToMarker("Verse", among: [
            MarkerState(id: 0, name: names[0], position: "9.1.1.1"),
            MarkerState(id: 1, name: names[1], position: "17.1.1.1"),
            MarkerState(id: 2, name: "Chorus", position: "25.1.1.1"),
        ])
        #expect(outcome.positions.isEmpty)
        #expect(outcome.body["error"] as? String == "ambiguous_target_name")
        #expect(outcome.body["ambiguous_marker_indices"] as? [Int] == [0, 1])
        let candidates = try #require(outcome.body["ambiguous_markers"] as? [[String: Any]])
        #expect(candidates.compactMap { $0["name"] as? String } == names)
        #expect(candidates.compactMap { $0["position"] as? String } == ["9.1.1.1", "17.1.1.1"])
        #expect(!(try #require(outcome.body["write_attempted"] as? Bool)))
    }

    @Test func gotoMarkerDoesNotMoveWhenTheListCannotBeRead() async throws {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility)  // its nav.get_markers answer is not a marker list
        await router.register(ax)
        let cache = StateCache()
        await cache.updateMarkers([MarkerState(id: 0, name: "Verse", position: "5.1.1.1")])

        let result = await NavigateDispatcher.handle(
            command: "goto_marker", params: ["name": .string("Verse")], router: router, cache: cache
        )

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "readback_unavailable")
        #expect(await ax.executedOps.allSatisfy { $0.0 != "transport.goto_position" })
    }

    // MARK: - Reading the open Marker List

    /// A one-marker list whose named read fails the given number of times before it answers.
    private func markerList(failing target: FlakyRead.Target, times: Int) -> (runtime: AXLogicProElements.Runtime, flaky: FlakyRead) {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(1), arrange = builder.element(2), list = builder.element(3), table = builder.element(4)
        let row = builder.element(5), name = builder.element(6)
        builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
        builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, list])
        for (window, title) in [(arrange, "P - 트랙"), (list, "P - 마커 목록")] {
            builder.setAttribute(window, kAXTitleAttribute as String, title)
            builder.setAttribute(window, kAXDocumentAttribute as String, "/P.logicx")
        }
        builder.setAttribute(table, kAXRoleAttribute as String, kAXTableRole as String)
        builder.setChildren(list, [table])
        builder.setAttribute(row, kAXRoleAttribute as String, kAXRowRole as String)
        builder.setAttribute(table, "AXRows", [row])
        builder.setChildren(table, [row])
        let position = builder.element(7)
        builder.setAttribute(position, kAXDescriptionAttribute as String, "9 1 1 1 ")
        builder.setAttribute(name, kAXDescriptionAttribute as String, "Verse")
        let contents: [(id: Int, child: AXUIElement?)] = [(10, nil), (11, position), (12, name)]
        let cells = contents.map { id, child in
            let cell = builder.element(id)
            builder.setAttribute(cell, kAXRoleAttribute as String, kAXCellRole as String)
            if let child { builder.setChildren(cell, [child]) }
            return cell
        }
        builder.setChildren(row, cells)
        let flaky = FlakyRead(element: target == .name ? name : arrange,
                              attribute: (target == .name ? kAXDescriptionAttribute : kAXDocumentAttribute) as String, times: times)
        let runtime = builder.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: { flaky.fails($0, $1, counting: target == .project) ? .some(nil) : nil },
            attributeValueResultHandler: {
                flaky.fails($0, $1, counting: target == .name)
                    ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
            },
            setAttributeHandler: nil, performActionHandler: nil
        )
        return (runtime, flaky)
    }

    @Test(arguments: FlakyRead.Target.allCases)
    func aListThatIsUnreadableForAMomentIsReadAgain(target: FlakyRead.Target) throws {
        let fixture = markerList(failing: target, times: 2)

        let result = AccessibilityChannel.defaultGetMarkers(runtime: fixture.runtime)

        let markers = try #require(try? JSONDecoder().decode([MarkerState].self, from: Data(result.message.utf8)))
        #expect(markers.map(\.name) == ["Verse"])
        #expect(fixture.flaky.failures == 2)
    }

    @Test func aListThatStaysUnreadableIsRefusedWithWhereItFailed() throws {
        let fixture = markerList(failing: .name, times: .max)

        let result = AccessibilityChannel.defaultGetMarkers(runtime: fixture.runtime)

        let body = try #require(sharedJSONObject(result.message))
        #expect(!result.isSuccess)
        #expect(body["reason"] as? String == "marker_list_rows_unreadable")
        #expect(body["marker_read_failure_site"] as? String == "cell")
        #expect(fixture.flaky.failures == AXLogicProElements.markerListReadAttempts, "the re-read is bounded")
    }
}
