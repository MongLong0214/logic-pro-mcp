import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// #1602: Logic's System Overload alert is named in the one blocking-dialog refusal every write
// family shares, from the same census that decided the refusal. The alert could not be raised on
// demand on this Mac, so the AX shape below is the standard alert layout (dialog window or sheet,
// heading and message as static texts, one button), assumed rather than captured.

private func overloadObject(_ raw: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
}

/// Heading and message of every Apple row value the label carries, all ten locales.
private let appleRows: [(heading: String, message: String)] = AXLocalePolicy.systemOverloadAlertText.labels.map {
    let lines = $0.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    return (lines[0], lines[1])
}

private func staticText(_ builder: FakeAXRuntimeBuilder, _ id: Int, _ value: String) -> AXUIElement {
    let element = builder.element(id)
    builder.setAttribute(element, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(element, kAXValueAttribute as String, value)
    return element
}

/// A dialog window carrying `dialogTexts`, beside an ordinary arrange window, optionally with a
/// sheet on the arrange window carrying `sheetTexts`.
private func census(dialogTexts: [String]?, sheetTexts: [String]? = nil) -> AXLogicProElements.Runtime {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1)
    let arrange = builder.element(3)
    builder.setAttribute(arrange, kAXTitleAttribute as String, "Demo - Tracks")
    var windows: [AXUIElement] = []
    if let dialogTexts {
        let dialog = builder.element(2)
        builder.setAttribute(dialog, kAXSubroleAttribute as String, kAXDialogSubrole as String)
        let ok = builder.element(9)
        builder.setAttribute(ok, kAXRoleAttribute as String, kAXButtonRole as String)
        builder.setAttribute(ok, kAXTitleAttribute as String, "OK")
        let texts = dialogTexts.enumerated().map { staticText(builder, 10 + $0.offset, $0.element) }
        builder.setChildren(dialog, texts + [ok])
        windows.append(dialog)
    }
    if let sheetTexts {
        let sheet = builder.element(4)
        builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
        builder.setChildren(sheet, sheetTexts.enumerated().map { staticText(builder, 20 + $0.offset, $0.element) })
        builder.setChildren(arrange, [sheet])
    }
    windows.append(arrange)
    builder.setAttribute(app, kAXWindowsAttribute as String, windows)
    builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
    return builder.makeLogicRuntime(appElement: app)
}

@Test func testIssue1602OverloadAlertIsNamedInEveryLocaleAndLayout() {
    #expect(appleRows.count == 30)
    for row in appleRows {
        for texts in [[row.heading, row.message], [row.heading + "\n" + row.message]] {
            let decision = AXLogicProElements.dialogPresenceDecision(runtime: census(dialogTexts: texts))
            #expect(decision.reason == .blockingWindowFound)
            #expect(decision.knownAlert == "system_overload", "\(texts)")
        }
    }
}

@Test func testIssue1602APrefixOrAHeadingAloneIsNotTheAlert() {
    // Logic's own `%@ not added\nContains already compressed audio!` with a file named after the alert.
    for texts in [["System Overload.mp3 not added\nContains already compressed audio!"],
                  ["System Overload"],
                  ["Save changes?", "The audio engine was unable to process all required data in time."]] {
        let decision = AXLogicProElements.dialogPresenceDecision(runtime: census(dialogTexts: texts))
        #expect(decision.reason == .blockingWindowFound)
        #expect(decision.knownAlert == nil, "\(texts)")
    }
}

@Test func testIssue1602OverloadSheetBesideAnUnrelatedDialogIsNamed() throws {
    let korean = try #require(appleRows.first { $0.heading == "시스템 과부하" })
    let decision = AXLogicProElements.dialogPresenceDecision(runtime: census(
        dialogTexts: ["Save changes?"], sheetTexts: [korean.heading, korean.message]))
    #expect(decision.reason == .blockingWindowFound)
    #expect(decision.knownAlert == "system_overload")
}

@Test func testIssue1602AFailedCensusNeverNamesTheAlert() throws {
    let object = try #require(overloadObject(sharedToolText(blockingLogicDialogResult(
        operation: "transport.play", info: nil,
        decision: (reason: .windowChildrenUnreadable, windowsReadError: nil, knownAlert: "system_overload")))))
    #expect(object["blocking_alert"] == nil)
    #expect(!(try #require(object["refusal_names_an_actual_dialog"] as? Bool)))
}

@Test(arguments: ["transport.play", "mixer.set_volume", "track.set_mute", "edit.undo", "navigate.goto_marker", "project.save"])
func testIssue1602EveryFamilyRefusesWithTheSameNamedReason(operation: String) throws {
    let runtime = census(dialogTexts: [appleRows[0].heading, appleRows[0].message])
    let result = blockingLogicDialogResult(
        operation: operation, info: AXLogicProElements.blockingDialogInfo(runtime: runtime),
        decision: AXLogicProElements.dialogPresenceDecision(runtime: runtime))
    #expect(try #require(result.isError))
    let object = try #require(overloadObject(sharedToolText(result)))
    #expect(object["error"] as? String == "unsupported_state")
    #expect(object["blocking_alert"] as? String == "system_overload")
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    #expect(try #require(object["hint"] as? String).contains("System Overload alert is open"))
}

@Test func testIssue1602OtherDialogRefusalIsNotNamedOverload() throws {
    let runtime = census(dialogTexts: ["Save changes?"])
    let object = try #require(overloadObject(sharedToolText(blockingLogicDialogResult(
        operation: "mixer.set_volume", info: AXLogicProElements.blockingDialogInfo(runtime: runtime),
        decision: AXLogicProElements.dialogPresenceDecision(runtime: runtime)))))
    #expect(object["blocking_alert"] == nil)
}
