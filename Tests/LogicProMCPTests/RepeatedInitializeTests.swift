import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Suite("Repeated initialize (#2031)")
struct RepeatedInitializeTests {
    private func initialize(_ id: Int, version: String = "2025-11-25") -> String {
        probeRequestFrame(id: id, method: "initialize", params: """
        {"protocolVersion":"\(version)","capabilities":{"experimental":{"extension":{}}},
         "clientInfo":{"name":"caller-\(id)","version":"\(id)"}}
        """.replacingOccurrences(of: "\n", with: ""))
    }

    private func call(_ transport: MCPProtocolProbeTransport, id: Int) async throws {
        await transport.queueJSON(probeToolCallFrame(
            id: id, name: "logic_system", command: "list_recent_traces"))
        let frame = try await waitForProbeResponse(transport, id: id)
        let result = try #require(frame["result"] as? [String: Any])
        let refused = result["isError"] as? Bool ?? false
        #expect(!refused)
        #expect(result["content"] != nil)
    }

    @Test func tenHandshakesAndCalls() async throws {
        let server = LogicProServer(pollerRuntime: .fastTest)
        let transport = MCPProtocolProbeTransport()
        try await server.startProtocolProbe(transport: transport)
        try await call(transport, id: 0) // Pin the SDK's non-strict pre-initialize dispatch.
        var baseline: Data?
        let versions = ["2025-11-25", "2025-11-25", "2025-03-26", "2025-06-18", "unknown"]
        for index in 0..<10 {
            let id = index * 2 + 1
            let version = versions[index % versions.count]
            await transport.queueJSON(initialize(id, version: version))
            let frame = try await waitForProbeResponse(transport, id: id)
            var result = try #require(frame["result"] as? [String: Any])
            let negotiated = result.removeValue(forKey: "protocolVersion") as? String
            #expect(negotiated == (version == "unknown" ? Version.latest : version))
            #expect(result["serverInfo"] != nil)
            #expect(result["capabilities"] != nil)
            let details = try canonicalJSONObjectData(result)
            if index == 0 { baseline = details }
            #expect(details == baseline)
            await transport.queueJSON(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            try await call(transport, id: id + 1)
        }
        await server.stopProtocolProbe()
    }

    @Test func malformedRepeatsLeaveSessionUsable() async throws {
        let server = LogicProServer(pollerRuntime: .fastTest)
        let transport = MCPProtocolProbeTransport()
        try await server.startProtocolProbe(transport: transport)
        await transport.queueJSON(probeInitializeFrame())
        _ = try await waitForProbeResponse(transport, id: 1)
        var id = 2
        for key in ["protocolVersion", "capabilities", "clientInfo"] {
            for replacement in [nil, 42] {
                var params: [String: Any] = ["protocolVersion": "2025-03-26", "capabilities": [:],
                                             "clientInfo": ["name": "client", "version": "1"]]
                if let replacement { params[key] = replacement } else { params.removeValue(forKey: key) }
                let data = try canonicalJSONObjectData(params)
                await transport.queueJSON(probeRequestFrame(
                    id: id, method: "initialize", params: String(decoding: data, as: UTF8.self)))
                let frame = try await waitForProbeResponse(transport, id: id)
                #expect((frame["error"] as? [String: Any])?["code"] as? Int == -32602)
                id += 1
            }
        }
        await transport.queueJSON(initialize(id))
        let reply = try await waitForProbeResponse(transport, id: id)
        #expect(reply["result"] != nil)
        try await call(transport, id: id + 1)
        await server.stopProtocolProbe()
    }

    @Test func theFirstHandshakeStaysTheSDKsToJudge() async throws {
        let server = LogicProServer(pollerRuntime: .fastTest)
        let transport = MCPProtocolProbeTransport()
        try await server.startProtocolProbe(transport: transport)
        await transport.queueJSON(probeRequestFrame(
            id: 1, method: "initialize", params: #"{"protocolVersion":"2025-03-26"}"#))
        let first = try await waitForProbeResponse(transport, id: 1)
        #expect(first["result"] != nil)
        await transport.queueJSON(initialize(2))
        let again = try await waitForProbeResponse(transport, id: 2)
        #expect(again["result"] != nil)
        await server.stopProtocolProbe()
    }

    private actor Probe {
        var starts = 0
        var calls = 0
        var released = false
        var cancelled = false
        func handshake() { starts += 1 }
        func release() { released = true }
        func run() async throws {
            calls += 1
            do {
                while !released { try await Task.sleep(for: .milliseconds(5)) }
            } catch {
                cancelled = Task.isCancelled
                throw error
            }
        }
    }

    @Test func concurrentFirstRequests() async throws {
        let probe = Probe()
        let server = Server(name: "probe", version: "1", instructions: "Shared session")
        let transport = MCPProtocolProbeTransport()
        await transport.queueJSON(initialize(1))
        await transport.queueJSON(initialize(2, version: "2025-03-26"))
        try await server.start(transport: HandshakeTransport(transport)) { _, _ in
            await probe.handshake()
            try await Task.sleep(for: .milliseconds(30))
        }
        for (id, version) in [(1, "2025-11-25"), (2, "2025-03-26")] {
            let reply = try await waitForProbeResponse(transport, id: id)
            let result = try #require(reply["result"] as? [String: Any])
            #expect(result["protocolVersion"] as? String == version)
            #expect(result["instructions"] as? String == "Shared session")
        }
        #expect(await probe.starts == 1)
        await server.stop()
    }

    @Test(arguments: [false, true])
    func runningCall(cancel: Bool) async throws {
        let probe = Probe()
        let server = Server(name: "probe", version: "1", capabilities: .init(tools: .init()))
        let transport = MCPProtocolProbeTransport()
        await server.withMethodHandler(CallTool.self) { _ in
            try await probe.run()
            return CallTool.Result(content: [.text("finished")])
        }
        try await server.start(transport: HandshakeTransport(transport))
        await transport.queueJSON(probeInitializeFrame())
        _ = try await waitForProbeResponse(transport, id: 1)
        await transport.queueJSON(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        await transport.queueJSON(probeToolCallFrame(id: 2, name: "probe", command: "wait"))
        for _ in 0..<200 {
            if await probe.calls == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await probe.calls == 1)
        await transport.queueJSON(initialize(3))
        let reply = try await waitForProbeResponse(transport, id: 3)
        #expect(reply["result"] != nil)
        #expect(await !probe.cancelled)
        if cancel {
            await transport.queueJSON(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#)
            for _ in 0..<200 {
                if await probe.cancelled { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await probe.cancelled)
        } else {
            await probe.release()
            let frame = try await waitForProbeResponse(transport, id: 2)
            #expect(frame["result"] != nil)
        }
        await probe.release()
        await server.stop()
        let replies = await transport.frames().compactMap { try? JSONDecoder().decode(
            Response<CallTool>.self, from: Data($0.utf8)) }.filter { $0.id == .number(2) }
        #expect(replies.count == (cancel ? 0 : 1))
        #expect(await probe.calls == 1)
    }
}
