import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// #1602: Logic's System Overload alert is named in the one blocking-dialog refusal every write
// family shares. The alert could not be raised on demand on this Mac, so the AX shape below is the
// standard alert layout (dialog window, heading and body as static texts, one button), not a capture.

private func overloadObject(_ raw: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
}

private let overloadBody = "The audio engine was unable to process all required data in time."

private func overloadDialogRuntime(heading: String, combined: Bool = false) -> AXLogicProElements.Runtime {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1)
    let dialog = builder.element(2)
    let arrange = builder.element(3)
    let headingText = builder.element(4)
    let bodyText = builder.element(5)
    let okButton = builder.element(6)
    builder.setAttribute(dialog, kAXSubroleAttribute as String, kAXDialogSubrole as String)
    builder.setAttribute(headingText, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(headingText, kAXValueAttribute as String, combined ? heading + "\n" + overloadBody : heading)
    builder.setAttribute(bodyText, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(bodyText, kAXValueAttribute as String, overloadBody)
    builder.setAttribute(okButton, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(okButton, kAXTitleAttribute as String, "OK")
    builder.setChildren(dialog, combined ? [headingText, okButton] : [headingText, bodyText, okButton])
    builder.setAttribute(arrange, kAXTitleAttribute as String, "Demo - Tracks")
    builder.setAttribute(app, kAXWindowsAttribute as String, [dialog, arrange])
    builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
    return builder.makeLogicRuntime(appElement: app)
}

@Test(arguments: ["System Overload", "시스템 과부하", "システムが過負荷です", "Systemüberlastung",
                  "Sobrecarga del sistema", "Surcharge du système", "Sistema in sovraccarico",
                  "Sistema sovraccarico", "Sobrecarga do sistema", "系统过载", "系統超載"])
func testIssue1602OverloadAlertIsNamedInEveryLocale(heading: String) throws {
    for combined in [false, true] {
        let info = try #require(AXLogicProElements.blockingDialogInfo(runtime: overloadDialogRuntime(heading: heading, combined: combined)))
        #expect(info.knownAlert == "system_overload")
    }
}

@Test func testIssue1602OtherDialogIsNotNamedOverload() throws {
    let info = try #require(AXLogicProElements.blockingDialogInfo(runtime: overloadDialogRuntime(heading: "Save changes?")))
    #expect(info.knownAlert == nil)
    let object = try #require(overloadObject(sharedToolText(
        blockingLogicDialogResult(operation: "mixer.set_volume", info: info, sheetAlert: { nil }))))
    #expect(object["blocking_alert"] == nil)
}

@Test(arguments: ["transport.play", "mixer.set_volume", "track.set_mute", "edit.undo", "navigate.goto_marker", "project.save"])
func testIssue1602EveryFamilyRefusesWithTheSameNamedReason(operation: String) throws {
    let info = try #require(AXLogicProElements.blockingDialogInfo(runtime: overloadDialogRuntime(heading: "System Overload")))
    let result = blockingLogicDialogResult(operation: operation, info: info, sheetAlert: { nil })
    #expect(try #require(result.isError))
    let object = try #require(overloadObject(sharedToolText(result)))
    #expect(object["error"] as? String == "unsupported_state")
    #expect(object["blocking_alert"] as? String == "system_overload")
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    #expect(try #require(object["hint"] as? String).contains("System Overload alert is open"))
}

@Test func testIssue1602OverloadInSheetIsNamed() throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1)
    let arrange = builder.element(2)
    let sheet = builder.element(3)
    let heading = builder.element(4)
    builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
    builder.setAttribute(heading, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(heading, kAXValueAttribute as String, "시스템 과부하")
    builder.setChildren(sheet, [heading])
    builder.setChildren(arrange, [sheet])
    builder.setAttribute(app, kAXWindowsAttribute as String, [arrange])
    let runtime = builder.makeLogicRuntime(appElement: app)
    #expect(AXLogicProElements.knownAlertInSheets(runtime: runtime) == "system_overload")
    let object = try #require(overloadObject(sharedToolText(
        blockingLogicDialogResult(operation: "transport.play", info: nil,
                                  decision: (reason: .blockingWindowFound, windowsReadError: nil),
                                  sheetAlert: { AXLogicProElements.knownAlertInSheets(runtime: runtime) }))))
    #expect(object["blocking_alert"] as? String == "system_overload")
}
