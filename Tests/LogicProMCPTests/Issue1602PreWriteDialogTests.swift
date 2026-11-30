import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1602: a blocking Logic alert must refuse EVERY Logic write alike, not only transport, tracks and
/// project. Before, `mixer.set_volume` was dispatched with the alert open and could report State A.
@Suite("Issue1602 pre-write blocking dialog check covers every write family")
struct Issue1602PreWriteDialogTests {
    @Test func everyMutatingOperationIsRefusedOrOwnsItsOwnCheck() {
        for spec in OperationRegistry.specs where spec.mutability == Mutability.`mutating` {
            let shared = LogicProServer.needsSharedPreWriteDialogCheck(tool: spec.tool.rawValue, command: spec.command)
            let own = LogicProServer.toolsWithOwnPreWriteDialogCheck.contains(spec.tool)
            #expect(!(shared && own), "\(spec.id.rawValue) is checked twice")
        }
        for (tool, command) in [("logic_mixer", "set_volume"), ("logic_mixer", "set_pan"),
                                ("logic_mixer", "set_master_volume"), ("logic_edit", "undo"),
                                ("logic_navigate", "goto_bar"), ("logic_plugins", "set_param_verified")] {
            #expect(LogicProServer.needsSharedPreWriteDialogCheck(tool: tool, command: command), "\(tool).\(command)")
        }
        #expect(!LogicProServer.needsSharedPreWriteDialogCheck(tool: "logic_mixer", command: "get_state"))
    }

    @Test func mixerWriteIsRefusedWhileAnAlertIsOpen() async throws {
        let server = LogicProServer()
        let handlers = await server.makeHandlers(dialogPresent: { true })
        let result = await handlers.callTool(CallTool.Parameters(
            name: "logic_mixer",
            arguments: ["command": .string("set_volume"), "params": .object(["index": .int(0), "volume": .double(0.5)])]
        ))
        let isError = try #require(result.isError)
        #expect(isError)
        let text = sharedToolText(result)
        #expect(text.contains("unsupported_state"), "\(text)")
        #expect(text.contains("preflight_blocking_dialog"), "\(text)")
        #expect(text.contains("mixer.set_volume"), "\(text)")
        #expect(!text.contains("\"verified\":true"), "\(text)")
    }

    @Test func noAlertLeavesTheWriteToItsDispatcher() {
        #expect(LogicProServer.preWriteBlockingDialogRefusal(
            tool: "logic_mixer", command: "set_volume", dialogPresent: { false }) == nil)
    }
}
