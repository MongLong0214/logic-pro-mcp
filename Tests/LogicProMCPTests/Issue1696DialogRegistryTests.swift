import Testing
@testable import LogicProMCP

// #1696: the two client dialog operations are public, and answering a dialog is not itself refused
// by the shared "a dialog is open" pre-write check. Uses only APIs that exist on origin/main, so this
// suite is the RED half on a tree without the feature.
@Suite("Issue1696 dialog operations are registered")
struct Issue1696DialogRegistryTests {
    @Test func dialogStateIsAReadOnlySystemOperation() throws {
        let spec = OperationRegistry.spec(tool: "logic_system", command: "dialog_state")
        #expect(spec?.id.rawValue == "system.dialog_state")
        #expect(spec?.mutability == Mutability.readOnly)
    }

    @Test func dialogRespondTakesRefButtonAndConfirm() throws {
        let spec = OperationRegistry.spec(tool: "logic_system", command: "dialog_respond")
        #expect(spec?.id.rawValue == "system.dialog_respond")
        #expect(spec?.mutability == Mutability.`mutating`)
        #expect(try #require(spec?.allowedParams.isSuperset(of: ["dialog_ref", "button", "label", "confirm"])))
    }

    @Test func dialogRespondIsNotRefusedBecauseADialogIsOpen() {
        #expect(OperationRegistry.spec(tool: "logic_system", command: "dialog_respond") != nil)
        #expect(!LogicProServer.needsSharedPreWriteDialogCheck(tool: "logic_system", command: "dialog_respond"))
        // Control: another mutating system write that drives Logic's UI is still checked.
        #expect(LogicProServer.needsSharedPreWriteDialogCheck(tool: "logic_system", command: "setup_arm_key"))
    }
}
