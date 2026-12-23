import Foundation
import MCP
import Testing
@testable import LogicProMCP

private actor StructuredContentJSONChannel: Channel {
    // #1516: rewind routes to Accessibility alone, so the stub answers as Accessibility.
    nonisolated let id: ChannelID = .accessibility
    private let response: String
    private(set) var executed: [String] = []

    init(response: String) {
        self.response = response
    }

    func start() async throws {}
    func stop() async {}
    func healthCheck() async -> ChannelHealth { .healthy(detail: "structured-content-stub") }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executed.append(operation)
        guard operation == "transport.rewind" else {
            return .error("unexpected operation: \(operation)")
        }
        return .success(response)
    }
}

@Suite(.serialized)
struct StructuredContentTests {
    @Test("tools_call_includes_structured_content_all_tools")
    func toolsCallIncludesStructuredContentAllTools() async throws {
        let server = LogicProServer(pollerRuntime: .fastTest)
        let handlers = await server.makeHandlers()
        let cases: [(tool: String, command: String, params: [String: Value])] = [
            ("logic_transport", "set_tempo", [:]),
            ("logic_tracks", "rename", [:]),
            ("logic_mixer", "set_volume", [:]),
            ("logic_midi", "send_note", [:]),
            ("logic_edit", "quantize", [:]),
            ("logic_navigate", "goto_bar", [:]),
            ("logic_project", "open", [:]),
            ("logic_audio", "analyze_file", [:]),
            ("logic_system", "health", [:]),
            // Empty, as the others are: with no channel registered it answers channels_exhausted at once.
            // This used to send a complete request and hold the process-wide verified-op gate so it
            // stopped early, which refused every other suite's verified op running meanwhile (#1104).
            ("logic_plugins", "set_param_verified", [:]),
        ]

        #expect(ServerCatalog.tools.count == 10)
        for tool in ServerCatalog.tools {
            #expect(tool.outputSchema != nil, "\(tool.name) must advertise outputSchema")
        }

        for item in cases {
            let result = await handlers.callTool(.init(
                name: item.tool,
                arguments: [
                    "command": .string(item.command),
                    "params": .object(item.params),
                ]
            ))
            let text = sharedToolText(result)
            let textObject = try #require(sharedJSONObject(text), "\(item.tool).\(item.command) must return JSON object text")
            let structured = try #require(result.structuredContent, "\(item.tool).\(item.command) must include structuredContent")
            let structuredData = try JSONEncoder().encode(structured)
            let structuredObject = try #require(JSONSerialization.jsonObject(with: structuredData) as? [String: Any])

            #expect(try canonicalJSONObjectData(structuredObject) == canonicalJSONObjectData(textObject))
        }
    }

    /// A ceiling for "the harness gives up", not a latency assertion. The measured response was
    /// 1.52s; this is generous enough that machine speed and load do not decide the verdict, and
    /// small enough that a genuine hang still fails the run rather than stalling it.
    private static let accessibilityBackedProbeBudget: UInt64 = 30_000_000_000

    @Test("tools_call_probe_includes_structured_content", processInspectionUnavailableInSandbox)
    func toolsCallProbeIncludesStructuredContent() async throws {
        let server = LogicProServer(pollerRuntime: .fastTest)
        let transport = MCPProtocolProbeTransport()
        try await server.startProtocolProbe(transport: transport)
        defer { Task { await server.stopProtocolProbe() } }

        await transport.queueJSON(probeInitializeFrame(id: 1))
        _ = try await waitForProbeResponse(transport, id: 1)

        await transport.queueJSON(probeToolCallFrame(id: 2, name: "logic_system", command: "health"))
        // The probe helper's 1s default is a budget for a protocol round trip, and this one is not
        // that: `logic_system health` walks Accessibility. Measured here at 1.52s with a correct
        // `result` in the frame — so the harness was giving up half a second before the answer
        // arrived and reporting `result` as nil. That is absence of observation, not a defect, and
        // it made this test fail intermittently on `origin/main` as well as on feature branches.
        //
        // Nothing below is relaxed: the assertions on `structuredContent` and its equality with the
        // text payload are unchanged, so a genuinely malformed response still fails. This only
        // stops the harness from blinking first. A real hang still fails, just later.
        let response = try await waitForProbeResponse(
            transport, id: 2, timeoutNanoseconds: Self.accessibilityBackedProbeBudget)
        let result = try #require(response["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        let firstContent = try #require(content.first)
        let text = try #require(firstContent["text"] as? String)
        let textObject = try #require(sharedJSONObject(text))
        let structured = try #require(result["structuredContent"] as? [String: Any])

        #expect(try canonicalJSONObjectData(structured) == canonicalJSONObjectData(textObject))
    }

    @Test("channel_result_path_dispatcher_response_includes_structured_content")
    func channelResultPathDispatcherResponseIncludesStructuredContent() async throws {
        let json = #"{"success":true,"verified":false,"state":"B","operation":"transport.rewind"}"#
        let router = ChannelRouter()
        let channel = StructuredContentJSONChannel(response: json)
        await router.register(channel)

        let result = await TransportDispatcher.handle(
            command: "rewind",
            params: [:],
            router: router,
            cache: StateCache()
        )
        let textObject = try #require(sharedJSONObject(sharedToolText(result)))
        let structured = try #require(result.structuredContent)
        let structuredData = try JSONEncoder().encode(structured)
        let structuredObject = try #require(JSONSerialization.jsonObject(with: structuredData) as? [String: Any])

        #expect(try canonicalJSONObjectData(structuredObject) == canonicalJSONObjectData(textObject))
        // The supplied State B came back, not a routing error with the same text in both places.
        #expect(await channel.executed == ["transport.rewind"])
        let supplied = try #require(sharedJSONObject(json))
        for (key, value) in supplied {
            let kept = try #require(textObject[key], "the reply lost \(key)")
            #expect(try canonicalJSONObjectData(["v": kept]) == canonicalJSONObjectData(["v": value]), "\(key)")
        }
    }
}
