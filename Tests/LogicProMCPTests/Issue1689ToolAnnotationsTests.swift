import MCP
import Testing
@testable import LogicProMCP

/// #1689: every listed tool carries a title and all four behaviour hints, and each hint holds for
/// every command the operation registry routes to that tool.
@Suite("Issue1689 tool annotations")
struct Issue1689ToolAnnotationsTests {
    static let entries = OperationCatalog.snapshot().operations

    @Test("every tool has a title and all four hints", arguments: [CommandSchemaProjection.Mode.legacy, .rich])
    func everyToolIsAnnotated(mode: CommandSchemaProjection.Mode) {
        let tools = CommandSchemaProjection.listedTools(ServerCatalog.tools, mode: mode, strictParams: true)
        #expect(tools.count == 10)
        for tool in tools {
            let a = tool.annotations
            let complete = tool.title?.isEmpty == false && a.title == tool.title
                && a.readOnlyHint != nil && a.destructiveHint != nil
                && a.idempotentHint != nil && a.openWorldHint != nil
            #expect(complete, "\(tool.name) lacks a title or a hint")
        }
    }

    @Test("each hint agrees with every command of its tool")
    func hintsMatchCommandTable() {
        for tool in ServerCatalog.tools {
            let commands = Self.entries.filter { $0.tool == tool.name }
            let hasCommands = !commands.isEmpty
            #expect(hasCommands, "\(tool.name) has no registry commands")
            let a = tool.annotations
            let readOnly = commands.allSatisfy { $0.mutability == "read_only" }
            let readOnlyAgrees = a.readOnlyHint == readOnly
            #expect(readOnlyAgrees, "\(tool.name) readOnlyHint")
            let writes = commands.contains { $0.mutability == "mutating" }
            let destructiveAgrees = a.destructiveHint == writes
            #expect(destructiveAgrees, "\(tool.name) destructiveHint")
            let idempotent = commands.allSatisfy { $0.retry == "idempotent" }
            let idempotentAgrees = a.idempotentHint == idempotent
            #expect(idempotentAgrees, "\(tool.name) idempotentHint")
            let closedWorld = a.openWorldHint == false
            #expect(closedWorld, "\(tool.name) openWorldHint")
        }
    }

    @Test("a mutating command added to a read-only tool flips its hints")
    func newCommandMovesTheHints() {
        let reads = Self.entries.filter { $0.tool == "logic_audio" }
        let before = CommandSchemaProjection.annotations(toolName: "logic_audio", entries: reads)
        let first = reads[0]
        let writer = OperationCatalogEntry(
            id: "audio.fake_write", tool: first.tool, command: "fake_write", mutability: "mutating",
            target: first.target, confirmation: first.confirmation, verification: first.verification,
            retry: first.retry, deadline: first.deadline, availability: first.availability,
            allowedParams: [], capability: first.capability, dirtySections: [], indexBinding: nil)
        let after = CommandSchemaProjection.annotations(toolName: "logic_audio", entries: reads + [writer])
        let flipped = before.readOnlyHint == true && before.destructiveHint == false
            && after.readOnlyHint == false && after.destructiveHint == true
        #expect(flipped)
    }
}
