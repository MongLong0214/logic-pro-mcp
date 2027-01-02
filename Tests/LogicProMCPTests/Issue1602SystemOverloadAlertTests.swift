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
private func census(dialogTexts: [String]?, sheetTexts: [String]? = nil, dialogTitle: String = "",
                    dialogButtons: [String] = ["OK"]) -> AXLogicProElements.Runtime {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1)
    let arrange = builder.element(3)
    builder.setAttribute(arrange, kAXTitleAttribute as String, "Demo - Tracks")
    var windows: [AXUIElement] = []
    if let dialogTexts {
        let dialog = builder.element(2)
        builder.setAttribute(dialog, kAXSubroleAttribute as String, kAXDialogSubrole as String)
        builder.setAttribute(dialog, kAXTitleAttribute as String, dialogTitle)
        let buttons = dialogButtons.enumerated().map { (offset, title) -> AXUIElement in
            let button = builder.element(30 + offset)
            builder.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(button, kAXTitleAttribute as String, title)
            return button
        }
        let texts = dialogTexts.enumerated().map { staticText(builder, 10 + $0.offset, $0.element) }
        builder.setChildren(dialog, texts + buttons)
        windows.append(dialog)
    }
    if let sheetTexts {
        let sheet = builder.element(4)
        builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
        let sheetOK = builder.element(8)
        builder.setAttribute(sheetOK, kAXRoleAttribute as String, kAXButtonRole as String)
        builder.setAttribute(sheetOK, kAXTitleAttribute as String, "OK")
        builder.setChildren(sheet, sheetTexts.enumerated().map { staticText(builder, 20 + $0.offset, $0.element) } + [sheetOK])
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

@Test func testIssue1602NameTitleAndButtonsComeFromTheSameModal() throws {
    // A Save Changes dialog beside an overload sheet: the refusal names the overload AND reports
    // the overload sheet's own title and buttons, never the Save dialog's.
    let english = appleRows[0]
    let runtime = census(dialogTexts: ["Save changes?"], sheetTexts: [english.heading, english.message],
                         dialogTitle: "Save Changes", dialogButtons: ["Don't Save", "Cancel", "Save"])
    let result = DialogGate.refusal(operation: "mixer.set_volume",
                                    census: AXLogicProElements.dialogCensus(runtime: runtime))
    let object = try #require(overloadObject(sharedToolText(result)))
    #expect(object["blocking_alert"] as? String == "system_overload")
    #expect(object["dialog_title"] as? String == english.heading)
    #expect(object["dialog_role"] as? String == (kAXSheetRole as String))
    #expect(object["dialog_buttons"] as? [String] == ["OK"])
    #expect(object["dialog_button_count"] as? Int == 1)
}

@Test func descriptionOnlySheetRefusal() throws {
    let b = FakeAXRuntimeBuilder()
    let app = b.element(1), window = b.element(2), sheet = b.element(3)
    let cancel = b.element(4), ok = b.element(5)
    b.setAttribute(app, "AXWindows", [window])
    b.setAttribute(app, "AXMainWindow", window)
    b.setChildren(window, [sheet])
    b.setRole(sheet, "AXSheet")
    b.setRole(cancel, "AXButton")
    b.setRole(ok, "AXButton")
    b.setAttribute(cancel, "AXTitle", "")
    b.setAttribute(cancel, "AXDescription", "Cancel")
    b.setAttribute(ok, "AXDescription", "OK")
    b.setChildren(sheet, [staticText(b, 6, "Delete Manual Flex Markers?"), staticText(b, 7, "Details"), cancel, ok])
    let runtime = b.makeLogicRuntime(appElement: app)
    let result = DialogGate.refusal(operation: "edit.region_tempo", census: AXLogicProElements.dialogCensus(runtime: runtime))
    let object = try #require(overloadObject(sharedToolText(result)))
    #expect(object["dialog_title"] as? String == "Delete Manual Flex Markers?")
    #expect(object["dialog_buttons"] as? [String] == ["Cancel", "OK"])
    #expect(object["dialog_button_count"] as? Int == 2)
    #expect(AXLogicProElements.titledButtons(of: sheet, runtime: runtime.ax).isEmpty)
}

@Test func testIssue1602UnrelatedDialogRefusalReportsThatDialog() throws {
    let runtime = census(dialogTexts: ["Save changes?"], dialogTitle: "Save Changes",
                         dialogButtons: ["Don't Save", "Cancel", "Save"])
    let object = try #require(overloadObject(sharedToolText(DialogGate.refusal(
        operation: "mixer.set_volume", census: AXLogicProElements.dialogCensus(runtime: runtime)))))
    #expect(object["blocking_alert"] == nil)
    #expect(object["dialog_title"] as? String == "Save Changes")
    #expect(object["dialog_buttons"] as? [String] == ["Don't Save", "Cancel", "Save"])
}

/// A census whose first read of the arrange window's children fails (not retried) and whose later
/// reads show an overload sheet. A refusal that read the screen again would name the overload.
private final class ChangingCensus: @unchecked Sendable {
    let counter: ReadCounter
    var childrenReads: Int { counter.reads }
    let runtime: AXLogicProElements.Runtime
    init() {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(1)
        let arrange = builder.element(3)
        let sheet = builder.element(4)
        builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
        builder.setChildren(sheet, [staticText(builder, 20, appleRows[0].heading),
                                    staticText(builder, 21, appleRows[0].message)])
        builder.setChildren(arrange, [sheet])
        builder.setAttribute(app, kAXWindowsAttribute as String, [arrange])
        let counter = ReadCounter()
        nonisolated(unsafe) let target = arrange
        runtime = builder.makeLogicRuntime(
            appElement: app,
            childrenResultHandler: { element in
                guard CFEqual(element, target) else { return nil }
                counter.reads += 1
                return counter.reads == 1
                    ? .failure(AXHelpers.AXStatusError(raw: AXError.apiDisabled.rawValue)) : nil
            },
            setAttributeHandler: nil, performActionHandler: nil)
        self.counter = counter
    }
}

private final class ReadCounter: @unchecked Sendable { var reads = 0 }

@Test func testIssue1602EntryPointsRefuseFromTheCensusTheyDecidedOn() async throws {
    for entry in ["server", "transport"] {
        let changing = ChangingCensus()
        let gate: @Sendable () -> Bool = { AXLogicProElements.dialogPresent(runtime: changing.runtime) }
        let result: CallTool.Result
        if entry == "server" {
            result = try #require(LogicProServer.preWriteBlockingDialogRefusal(
                tool: "logic_mixer", command: "set_volume", dialogPresent: gate))
        } else {
            result = await TransportDispatcher.handle(
                command: "play", params: [:], router: ChannelRouter(), cache: StateCache(),
                sleep: { _ in }, dialogPresent: gate)
        }
        let object = try #require(overloadObject(sharedToolText(result)))
        #expect(object["dialog_presence_reason"] as? String == "window_children_unreadable", "\(entry)")
        #expect(object["blocking_alert"] == nil, "\(entry)")
        #expect(object["dialog_presence_census"] == nil, "\(entry)")
        #expect(changing.childrenReads == 1, "\(entry): the refusal must not read the screen again")
    }
}

@Test func testIssue1602WritesGoAheadOnceTheAlertIsDismissed() throws {
    // The same server session: refused while the overload alert is open, allowed on the very next
    // call after it is dismissed (nothing about the alert is cached between calls).
    let open = census(dialogTexts: [appleRows[0].heading, appleRows[0].message])
    let dismissed = census(dialogTexts: nil)
    let alertOpen = AlertState()
    let gate: @Sendable () -> Bool = {
        AXLogicProElements.dialogPresent(runtime: alertOpen.value ? open : dismissed)
    }
    let refused = try #require(LogicProServer.preWriteBlockingDialogRefusal(
        tool: "logic_mixer", command: "set_volume", dialogPresent: gate))
    #expect(overloadObject(sharedToolText(refused))?["blocking_alert"] as? String == "system_overload")
    alertOpen.value = false
    #expect(LogicProServer.preWriteBlockingDialogRefusal(
        tool: "logic_mixer", command: "set_volume", dialogPresent: gate) == nil)
}

private final class AlertState: @unchecked Sendable { var value = true }
