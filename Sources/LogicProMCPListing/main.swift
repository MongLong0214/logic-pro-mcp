// Listing build (#1690): serves the macOS server's tools, resources and prompts lists on any
// platform, so MCP directories that inspect servers in a Linux container can index it.
// It refuses every call. The lists come from Listing.swift, which Scripts/listing_snapshot.py
// generates from the macOS server; CI diffs this build's output against that server's.
import Foundation
import MCP

struct Listing: Decodable {
    let serverInfo: Server.Info
    let capabilities: Server.Capabilities
    let instructions: String?
    let tools: [Tool]
    let resources: [Resource]
    let resourceTemplates: [Resource.Template]
    let prompts: [Prompt]
}

let listing = try JSONDecoder().decode(Listing.self, from: Data(listingJSON.utf8))
let refusal = "This is the listing build of logic-pro-mcp. It only lists tools, resources and "
    + "prompts. Running them needs the macOS server with Logic Pro: "
    + "https://github.com/MongLong0214/logic-pro-mcp"

let server = Server(
    name: listing.serverInfo.name,
    version: listing.serverInfo.version,
    title: listing.serverInfo.title,
    instructions: listing.instructions,
    capabilities: listing.capabilities
)
await server.withMethodHandler(ListTools.self) { _ in ListTools.Result(tools: listing.tools) }
await server.withMethodHandler(ListResources.self) { _ in
    ListResources.Result(resources: listing.resources, nextCursor: nil)
}
await server.withMethodHandler(ListResourceTemplates.self) { _ in
    ListResourceTemplates.Result(templates: listing.resourceTemplates)
}
await server.withMethodHandler(ListPrompts.self) { _ in
    ListPrompts.Result(prompts: listing.prompts, nextCursor: nil)
}
await server.withMethodHandler(CallTool.self) { _ in
    CallTool.Result(content: [.text(text: refusal, annotations: nil, _meta: nil)], isError: true)
}
await server.withMethodHandler(ReadResource.self) { _ in throw MCPError.invalidRequest(refusal) }
await server.withMethodHandler(GetPrompt.self) { _ in throw MCPError.invalidRequest(refusal) }
await server.withMethodHandler(ResourceSubscribe.self) { _ in throw MCPError.invalidRequest(refusal) }
await server.withMethodHandler(ResourceUnsubscribe.self) { _ in throw MCPError.invalidRequest(refusal) }
try await server.start(transport: StdioTransport())
await server.waitUntilCompleted()
