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
        let server = LogicProServer(pollerRuntime: .fastTest)
        let handlers = await server.makeHandlers(dialogPresent: { true })
        let result = await handlers.callTool(CallTool.Parameters(
            name: "logic_mixer",
            arguments: ["command": .string("set_volume"), "params": .object(["index": .int(0), "level_db": .string("-20.0")])]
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

    /// Review round 1 (DIALOG-EXPORT-01): the support bundle only writes local files, so an alert over
    /// Logic, or Logic not running (an unresolved AX root counts as blocked), must not disable it.
    @Test func supportBundleExportIsNotRefusedByTheLogicDialogProbe() async throws {
        #expect(!LogicProServer.needsSharedPreWriteDialogCheck(tool: "logic_system", command: "export_support_bundle"))
        #expect(LogicProServer.preWriteBlockingDialogRefusal(
            tool: "logic_system", command: "export_support_bundle", dialogPresent: { true }) == nil)

        let rootKey = "LOGIC_MCP_SUPPORT_BUNDLE_ROOT_OVERRIDE"
        let previousRoot = getenv(rootKey).map { String(cString: $0) }
        setenv(rootKey, FileManager.default.temporaryDirectory.path, 1)
        defer {
            if let previousRoot { setenv(rootKey, previousRoot, 1) } else { unsetenv(rootKey) }
        }
        let reached = ExporterCallCounter()
        let handlers = await LogicProServer(pollerRuntime: .fastTest).makeHandlers(
            dialogPresent: { true },
            supportBundleExporter: { directory, _ in
                reached.increment()
                return .init(directory: directory, files: [])
            }
        )
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("logic-pro-mcp-1602-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let result = await handlers.callTool(CallTool.Parameters(
            name: "logic_system",
            arguments: ["command": .string("export_support_bundle"),
                        "params": .object(["dir": .string(output.path)])]
        ))
        #expect(reached.count == 1, "exporter was not reached: \(sharedToolText(result))")
        #expect(!sharedToolText(result).contains("preflight_blocking_dialog"))
    }

    /// Review round 1 (DIALOG-BYPASS-01, setup half): the setup operations drive Logic's UI, so a blocking
    /// dialog must refuse them before any driver runs. The refusal is produced before dispatch, so a
    /// refusal here means zero driver calls.
    @Test func setupOperationsThatDriveLogicAreRefusedByTheDialogProbe() {
        for command in ["setup_arm_key", "setup_midi_key_commands"] {
            #expect(LogicProServer.needsSharedPreWriteDialogCheck(tool: "logic_system", command: command), "\(command)")
            let refusal = LogicProServer.preWriteBlockingDialogRefusal(
                tool: "logic_system", command: command, dialogPresent: { true })
            #expect(refusal != nil, "\(command) reached its driver while a dialog was open")
            if let refusal {
                #expect(sharedToolText(refusal).contains("preflight_blocking_dialog"), "\(command)")
            }
            #expect(LogicProServer.preWriteBlockingDialogRefusal(
                tool: "logic_system", command: command, dialogPresent: { false }) == nil, "\(command)")
        }
        // setup_control_surface answers consent_required from its dispatcher first, so it is not refused here.
        #expect(!LogicProServer.needsSharedPreWriteDialogCheck(tool: "logic_system", command: "setup_control_surface"))
    }
}

private final class ExporterCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
