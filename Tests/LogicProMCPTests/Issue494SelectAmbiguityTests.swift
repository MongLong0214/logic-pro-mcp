import Foundation
import Testing
@testable import LogicProMCP

private actor Issue494StateASelectChannel: Channel {
    nonisolated let id: ChannelID = .mcu
    var executedOps: [(String, [String: String])] = []

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executedOps.append((operation, params))
        return .success(HonestContract.encodeStateA(extras: [
            "requested": Int(params["index"] ?? "0") ?? 0,
            "observed": Int(params["index"] ?? "0") ?? 0,
        ]))
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "Issue #494 State A select fixture")
    }
}

@Test("Issue494: track.select by ambiguous name fails closed")
func issue494SelectByAmbiguousNameFailsClosed() async throws {
    let router = ChannelRouter()
    let channel = Issue494StateASelectChannel()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateTracks([
        TrackState(id: 1, name: "Studio Grand", type: .softwareInstrument),
        TrackState(id: 4, name: "Studio Grand", type: .softwareInstrument),
    ])

    let result = await TrackDispatcher.handle(
        command: "select",
        params: ["name": .string("Studio Grand")],
        router: router,
        cache: cache,
        liveTrackNames: sharedLiveTrackNames([1: "Studio Grand", 4: "Studio Grand", 5: "Studio Grand DI"])
    )

    let isError = try #require(result.isError as Bool?)
    #expect(isError, "ambiguous Studio Grand name must not return State A / verified true")
    guard isError else { return }

    let response = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(response["error"] as? String == "ambiguous_target_name")
    #expect(response["ambiguous_track_indices"] as? [Int] == [1, 4])
    guard let writeAttempted = response["write_attempted"] as? Bool,
          let safeToRetry = response["safe_to_retry"] as? Bool,
          let terminal = response["terminal"] as? Bool,
          let humanInterventionRequired = response["human_intervention_required"] as? Bool else {
        Issue.record("ambiguous selection omitted a required terminal Boolean field")
        return
    }
    #expect(!writeAttempted)
    #expect(!safeToRetry)
    #expect(terminal)
    #expect(response["terminal_scope"] as? String == "mcp_request_only")
    #expect(!humanInterventionRequired)
    #expect(response["human_intervention_requests"] as? Int == 0)
    #expect(response["human_dependent_transitions"] as? Int == 0)
    let hint = try #require(response["hint"] as? String)
    #expect(!hint.localizedCaseInsensitiveContains("use an unambiguous name"))
    #expect(!hint.localizedCaseInsensitiveContains("select by index"))
    #expect(await channel.executedOps.isEmpty, "ambiguous selection must not reach the router")
}

@Test("Issue494: track.select by unique name keeps State A")
func issue494SelectByUniqueNameKeepsStateA() async throws {
    let router = ChannelRouter()
    let channel = Issue494StateASelectChannel()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateTracks([
        TrackState(id: 7, name: "Studio Grand", type: .softwareInstrument),
    ])

    let result = await TrackDispatcher.handle(
        command: "select",
        params: ["name": .string("Studio Grand")],
        router: router,
        cache: cache,
        liveTrackNames: sharedLiveTrackNames([7: "Studio Grand"])
    )

    let isError = try #require(result.isError as Bool?)
    #expect(!isError)
    let response = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(try #require(response["success"] as? Bool))
    #expect(try #require(response["verified"] as? Bool))
    #expect(response["state"] as? String == "A")
    let operations = await channel.executedOps
    #expect(operations.count == 1)
    let operation = try #require(operations.first)
    #expect(operation.0 == "track.select")
    #expect(operation.1 == ["index": "7"])
}

@Test(arguments: ["Bass", "Bass ", "bass di", "bass"])
func issue2056ExactNameFirst(query: String) async throws {
    let router = ChannelRouter()
    let channel = Issue494StateASelectChannel()
    await router.register(channel)
    let result = await TrackDispatcher.handle(
        command: "select", params: ["name": .string(query)], router: router, cache: StateCache(),
        liveTrackNames: sharedLiveTrackNames([1: "Bass", 2: "Bass DI"])
    )
    let ops = await channel.executedOps
    if query == "bass" {
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["ambiguous_track_indices"] as? [Int] == [1, 2])
        #expect(ops.isEmpty)
    } else {
        #expect(ops.map { $0.1["index"] } == [query == "bass di" ? "2" : "1"])
    }
}
