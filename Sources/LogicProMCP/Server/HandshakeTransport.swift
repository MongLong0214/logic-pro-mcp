import Foundation
import Logging
import MCP

/// #2031: swift-sdk starts concurrent dispatch inside start(), before we can safely
/// replace its initialize handler. Keep exactly one SDK handshake on this connection.
/// Repeats never enter the SDK's pending request table (including cancellation).
actor HandshakeTransport: Transport {
    private let base: any Transport
    nonisolated let logger: Logger

    private struct Header: Decodable {
        let jsonrpc: String
        let method: String
        let id: MCP.ID
    }

    // Initialize.Parameters supplies defaults for missing fields in swift-sdk 0.12.1.
    private struct Handshake: Decodable {
        struct Params: Decodable {
            let protocolVersion: String
            let capabilities: Client.Capabilities
            let clientInfo: Client.Info
        }
        let id: MCP.ID
        let params: Params
    }

    private var pending: MCP.ID?
    private var waiting: [Handshake] = []
    private var initial: Initialize.Result?

    init(_ base: any Transport) async {
        self.base = base
        self.logger = await base.logger
    }

    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        let (stream, output) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let pump = Task {
            do {
                for try await frame in await base.receive() {
                    try Task.checkCancellation()
                    let decoder = JSONDecoder()
                    guard let header = try? decoder.decode(Header.self, from: frame),
                          header.method == Initialize.name, header.jsonrpc == "2.0" else {
                        output.yield(frame)
                        continue
                    }
                    let filtered = InitializeExperimentalFilter.filter(frame).frame
                    // The first one is the SDK's to judge, as before: it accepts missing fields.
                    if initial == nil, pending == nil {
                        pending = header.id
                        output.yield(filtered)
                        continue
                    }
                    guard let request = try? decoder.decode(Handshake.self, from: filtered) else {
                        let error = Response<Initialize>(id: header.id, error: .invalidParams(
                            "initialize requires protocolVersion, capabilities and clientInfo"))
                        try await base.send(JSONEncoder().encode(error))
                        continue
                    }
                    if let initial {
                        try await answer(request, using: initial)
                    } else {
                        waiting.append(request)
                    }
                }
                output.finish()
            } catch {
                output.finish(throwing: error)
            }
        }
        output.onTermination = { _ in pump.cancel() }
        return stream
    }

    func send(_ data: Data) async throws {
        try await base.send(data)
        guard let pending,
              let reply = try? JSONDecoder().decode(Response<Initialize>.self, from: data),
              reply.id == pending else { return }
        self.pending = nil
        initial = try? reply.result.get()
        let queued = waiting
        waiting.removeAll()
        for request in queued {
            switch reply.result {
            case .success(let result):
                try await answer(request, using: result)
            case .failure(let error):
                try await base.send(JSONEncoder().encode(Response<Initialize>(id: request.id, error: error)))
            }
        }
    }

    private func answer(_ request: Handshake, using first: Initialize.Result) async throws {
        // Version.negotiate is internal. The SDK stores its choice but never reads
        // it on this server. All handlers and tool schema choices are version-independent.
        let version = request.params.protocolVersion
        let result = Initialize.Result(
            protocolVersion: Version.supported.contains(version) ? version : Version.latest,
            capabilities: first.capabilities, serverInfo: first.serverInfo,
            instructions: first.instructions, _meta: first._meta)
        try await base.send(JSONEncoder().encode(Response<Initialize>(id: request.id, result: result)))
    }
}
