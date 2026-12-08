@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// #1696: `system.dialog_state` / `system.dialog_respond` against a fake AX tree shaped like Logic's
// close-with-unsaved-changes dialog as measured on Logic 13.0 in ko: a top-level AXDialog window
// whose AXDefaultButton is 저장 and whose AXCancelButton is 취소, with 저장하지 않음 as the third
// button. Labels are Korean on purpose: nothing here may depend on what a button says.

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var get: T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ new: T) { lock.lock(); value = new; lock.unlock() }
    func update(_ change: (inout T) -> Void) { lock.lock(); change(&value); lock.unlock() }
}

private final class DialogFixture: @unchecked Sendable {
    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let arrange: AXUIElement
    let dialog: AXUIElement
    let message: AXUIElement
    let group: AXUIElement
    let buttons: [AXUIElement]
    let windows: Box<[AXUIElement]>
    let pressed = Box<[Int]>([])
    /// What a press does to the windows list; nil closes the dialog.
    let onPress: Box<(@Sendable (AXUIElement) -> Void)?> = Box(nil)
    let failingReads = Box<Set<String>>([])
    private(set) var runtime: AXLogicProElements.Runtime!

    var save: AXUIElement { buttons[0] }
    var dontSave: AXUIElement { buttons[1] }
    var cancel: AXUIElement { buttons[2] }

    init(labels: [String] = ["저장", "저장하지 않음", "취소"]) {
        app = builder.element(1)
        dialog = builder.element(2)
        arrange = builder.element(4)
        message = builder.element(10)
        group = builder.element(11)
        builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
        builder.setAttribute(arrange, kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(arrange, kAXModalAttribute as String, false)
        builder.setAttribute(arrange, kAXTitleAttribute as String, "Fixture - 트랙")
        let builder = builder
        buttons = labels.enumerated().map { offset, label in
            let button = builder.element(100 + offset)
            builder.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(button, kAXTitleAttribute as String, label)
            return button
        }
        Self.makeDialog(builder, dialog, defaultButton: buttons[0], cancelButton: buttons[2])
        builder.setChildren(dialog, [message, group])
        builder.setChildren(group, buttons)
        builder.setAttribute(message, kAXRoleAttribute as String, kAXStaticTextRole as String)
        builder.setAttribute(message, kAXValueAttribute as String, "‘Fixture’ 문서의 변경 사항을 저장하겠습니까?")
        builder.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        windows = Box([arrange, dialog])

        let windows = windows, pressed = pressed, onPress = onPress, failingReads = failingReads
        let app = app, arrange = arrange
        runtime = builder.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: { element, attribute in
                guard attribute == (kAXWindowsAttribute as String), CFEqual(element, app) else { return nil }
                return AnyObject??.some(windows.get as NSArray)
            },
            attributeValueResultHandler: { element, attribute in
                guard failingReads.get.contains("\(builder.elementID(element)).\(attribute)") else { return nil }
                return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
            },
            setAttributeHandler: nil,
            performActionHandler: { element, action in
                guard action == (kAXPressAction as String) else { return false }
                pressed.update { $0.append(builder.elementID(element)) }
                if let effect = onPress.get { effect(element) } else { windows.set([arrange]) }
                return true
            }
        )
    }

    static func makeDialog(_ builder: FakeAXRuntimeBuilder, _ window: AXUIElement,
                           defaultButton: AXUIElement, cancelButton: AXUIElement?) {
        builder.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(window, kAXSubroleAttribute as String, kAXDialogSubrole as String)
        builder.setAttribute(window, kAXModalAttribute as String, true)
        builder.setAttribute(window, kAXTitleAttribute as String, "")
        builder.setAttribute(window, kAXDefaultButtonAttribute as String, defaultButton)
        if let cancelButton { builder.setAttribute(window, kAXCancelButtonAttribute as String, cancelButton) }
    }

    func id(_ element: AXUIElement) -> Int { builder.elementID(element) }
}

private func body(_ result: CallTool.Result) -> [String: Value] {
    guard case .object(let object)? = result.structuredContent else { return [:] }
    return object
}

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { return text } else { return nil } }.joined()
}

private func ref(_ fixture: DialogFixture, _ registry: ClientDialogRegistry) -> String {
    body(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))["dialog_ref"]?.stringValue ?? ""
}

private func respond(_ fixture: DialogFixture, _ registry: ClientDialogRegistry,
                     _ params: [String: Value]) async -> CallTool.Result {
    await ClientDialogCommands.respond(
        params: params, runtime: fixture.runtime, registry: registry, closeDeadline: .milliseconds(300)
    )
}

private func buttonRows(_ result: CallTool.Result) -> [[String]] {
    guard case .array(let buttons)? = body(result)["buttons"] else { return [] }
    return buttons.compactMap { value -> [String]? in
        guard case .object(let b) = value else { return nil }
        return [b["label"]?.stringValue ?? "", b["role"]?.stringValue ?? "",
                String(b["requires_confirm"]?.boolValue ?? false)]
    }
}

@Suite("Issue1696 client dialog state and respond")
struct Issue1696ClientDialogTests {
    @Test func stateReportsRolesFromAXAndOnlyCancelSkipsConfirm() throws {
        let fixture = DialogFixture()
        let result = ClientDialogCommands.state(runtime: fixture.runtime, registry: ClientDialogRegistry())
        #expect(result.isError != .some(true))
        #expect(try #require(body(result)["open"]?.boolValue))
        #expect(body(result)["owner"]?.stringValue == "window")
        #expect(body(result)["message"]?.stringValue == "‘Fixture’ 문서의 변경 사항을 저장하겠습니까?")
        #expect(buttonRows(result) == [["저장", "default", "true"], ["저장하지 않음", "other", "true"],
                                       ["취소", "cancel", "false"]])
    }

    // CONSENT-01: AXDefaultButton names Don't Save. It is reported as default and still needs consent,
    // whether chosen by role or by caption.
    @Test func aDestructiveDefaultButtonIsNeverPressedWithoutConfirm() async throws {
        let fixture = DialogFixture()
        fixture.builder.setAttribute(fixture.dialog, kAXDefaultButtonAttribute as String, fixture.dontSave)
        let registry = ClientDialogRegistry()
        let rows = buttonRows(ClientDialogCommands.state(runtime: fixture.runtime, registry: ClientDialogRegistry()))
        #expect(rows.contains(["저장하지 않음", "default", "true"]))
        let dialogRef = ref(fixture, registry)
        let choices: [[String: Value]] = [["button": "default"], ["button": "저장하지 않음"], ["label": "저장하지 않음"]]
        for choice in choices {
            var params = choice
            params["dialog_ref"] = .string(dialogRef)
            let result = await respond(fixture, registry, params)
            #expect(text(result).contains("confirmation_required"))
        }
        #expect(fixture.pressed.get.isEmpty)
        let cancel = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        #expect(body(cancel)["state"]?.stringValue == "A")
        #expect(fixture.pressed.get == [fixture.id(fixture.cancel)])
    }

    @Test func withoutACancelRoleEveryButtonNeedsConfirm() async {
        let fixture = DialogFixture()
        fixture.builder.removeAttribute(fixture.dialog, kAXCancelButtonAttribute as String)
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "취소"])
        #expect(text(result).contains("confirmation_required"))
        #expect(fixture.pressed.get.isEmpty)
    }

    // RECEIPT-01: a confirmed press whose dialog is gone is State A, verified.
    @Test func confirmedPressReturnsStateAVerified() async throws {
        let fixture = DialogFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "label": "저장하지 않음",
                                                       "confirm": true])
        #expect(result.isError != .some(true))
        #expect(body(result)["state"]?.stringValue == "A")
        #expect(try #require(body(result)["verified"]?.boolValue))
        #expect(try #require(body(result)["dialog_closed"]?.boolValue))
        #expect(try #require(body(result)["write_attempted"]?.boolValue))
        #expect(fixture.pressed.get == [fixture.id(fixture.dontSave)])
    }

    // BINDING-01: a new AX element with the same caption and role replaces one button.
    @Test func aReplacedButtonElementMakesTheRefStale() async {
        let fixture = DialogFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        let twin = fixture.builder.element(150)
        fixture.builder.setAttribute(twin, kAXRoleAttribute as String, kAXButtonRole as String)
        fixture.builder.setAttribute(twin, kAXTitleAttribute as String, "취소")
        fixture.builder.setAttribute(fixture.dialog, kAXCancelButtonAttribute as String, twin)
        fixture.builder.setChildren(fixture.group, [fixture.save, fixture.dontSave, twin])
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        #expect(text(result).contains("stale_dialog_ref"))
        #expect(fixture.pressed.get.isEmpty)
    }

    // BINDING-01: the same sheet element moved from window A to window B.
    @Test func aSheetMovedToAnotherWindowMakesTheRefStale() async {
        let fixture = DialogFixture()
        let b = fixture.builder
        let otherWindow = b.element(5)
        for window in [fixture.arrange, otherWindow] {
            b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setAttribute(window, kAXModalAttribute as String, false)
            b.setAttribute(window, kAXTitleAttribute as String, "Fixture - 트랙")
        }
        b.setAttribute(fixture.dialog, kAXRoleAttribute as String, kAXSheetRole as String)
        b.removeAttribute(fixture.dialog, kAXModalAttribute as String)
        b.setChildren(fixture.arrange, [fixture.dialog])
        fixture.windows.set([fixture.arrange, otherWindow])
        let registry = ClientDialogRegistry()
        let state = ClientDialogCommands.state(runtime: fixture.runtime, registry: registry)
        #expect(body(state)["owner"]?.stringValue == "sheet")
        let dialogRef = body(state)["dialog_ref"]?.stringValue ?? ""
        b.setChildren(fixture.arrange, [])
        b.setChildren(otherWindow, [fixture.dialog])
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        #expect(text(result).contains("stale_dialog_ref"))
        #expect(fixture.pressed.get.isEmpty)
    }

    // BINDING-01: a failed message read never becomes empty text; no ref is minted.
    @Test func aFailedTextReadMintsNoRef() throws {
        let fixture = DialogFixture()
        fixture.failingReads.set(["\(fixture.id(fixture.message)).\(kAXValueAttribute as String)"])
        let result = ClientDialogCommands.state(runtime: fixture.runtime, registry: ClientDialogRegistry())
        #expect(try #require(result.isError))
        #expect(text(result).contains("dialog_text_unreadable"))
        #expect(body(result)["dialog_ref"] == nil)
    }

    @Test func aChangedMessageMakesTheRefStale() async {
        let fixture = DialogFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        fixture.builder.setAttribute(fixture.message, kAXValueAttribute as String, "다른 질문")
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        #expect(text(result).contains("stale_dialog_ref"))
        #expect(fixture.pressed.get.isEmpty)
    }

    // DEADLINE-01: the deadline won before the press: nothing is pressed.
    @Test func aLostDeadlineClaimPressesNothing() async throws {
        let fixture = DialogFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        let context = OperationTraceContext(claimDeadlineEffect: { _ in false })
        let result = await OperationTraceContext.$current.withValue(context) {
            await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        }
        #expect(text(result).contains("deadline_passed"))
        #expect(!(try #require(body(result)["write_attempted"]?.boolValue)))
        #expect(fixture.pressed.get.isEmpty)
    }

    // DEADLINE-01: the press claims the boundary before it is sent, so a timeout after it reports
    // write_attempted:true.
    @Test func thePressClaimsTheDeadlineBoundaryFirst() async {
        let fixture = DialogFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        let claims = Box<[String]>([])
        let pressesAtClaim = Box<[Int]>([])
        let context = OperationTraceContext(claimDeadlineEffect: { stage in
            claims.update { $0.append(stage) }
            pressesAtClaim.set([fixture.pressed.get.count])
            return true
        })
        _ = await OperationTraceContext.$current.withValue(context) {
            await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        }
        #expect(claims.get == ["dialog_press"])
        #expect(pressesAtClaim.get == [0])
        #expect(fixture.pressed.get.count == 1)
    }

    // READBACK-01 + RECEIPT-01: pressing A opens sheet B while A stays open. Not closed, State B.
    @Test func aPressThatLeavesTheDialogAndOpensASheetIsStateB() async throws {
        let fixture = DialogFixture()
        let sheet = fixture.builder.element(20)
        fixture.builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
        fixture.onPress.set({ [builder = fixture.builder, dialog = fixture.dialog,
                               message = fixture.message, group = fixture.group] _ in
            builder.setChildren(dialog, [message, group, sheet])
        })
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "default",
                                                       "confirm": true])
        #expect(result.isError != .some(true))
        #expect(body(result)["state"]?.stringValue == "B")
        #expect(!(try #require(body(result)["verified"]?.boolValue)))
        #expect(!(try #require(body(result)["dialog_closed"]?.boolValue)))
        #expect(try #require(body(result)["write_attempted"]?.boolValue))
    }

    // READBACK-01: pressing A closes it and opens dialog B: answered, but not "closed".
    @Test func aPressThatOpensAnotherDialogIsNotReportedClosed() async throws {
        let fixture = DialogFixture()
        let next = fixture.builder.element(30)
        DialogFixture.makeDialog(fixture.builder, next, defaultButton: fixture.save, cancelButton: nil)
        fixture.onPress.set({ [windows = fixture.windows, arrange = fixture.arrange] _ in
            windows.set([arrange, next])
        })
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "default",
                                                       "confirm": true])
        #expect(try #require(body(result)["dialog_answered"]?.boolValue))
        #expect(!(try #require(body(result)["dialog_closed"]?.boolValue)))
        #expect(try #require(body(result)["another_dialog_open"]?.boolValue))
    }

    // REUSE-01: a press that leaves the dialog open; the same ref cannot press again, and two callers
    // racing on one ref press once.
    @Test func aRefIsClaimedOnce() async {
        let fixture = DialogFixture()
        fixture.onPress.set({ _ in })
        let registry = ClientDialogRegistry()
        let dialogRef = ref(fixture, registry)
        async let first = respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        async let second = respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        let results = await [first, second]
        #expect(fixture.pressed.get.count == 1)
        #expect(results.filter { text($0).contains("stale_dialog_ref") }.count == 1)
        let again = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": "cancel"])
        #expect(text(again).contains("stale_dialog_ref"))
        #expect(fixture.pressed.get.count == 1)
    }

    // SELECT-01: a button captioned "cancel" next to the AX cancel button "Cancel".
    @Test func aCaptionEqualToARoleTokenIsSelectableByLabel() async {
        let fixture = DialogFixture(labels: ["cancel", "저장하지 않음", "Cancel"])
        let registry = ClientDialogRegistry()
        let ambiguous = await respond(fixture, registry, ["dialog_ref": .string(ref(fixture, registry)),
                                                          "button": "cancel"])
        #expect(text(ambiguous).contains("button_ambiguous"))
        let byLabel = await respond(fixture, registry, ["dialog_ref": .string(ref(fixture, registry)),
                                                        "label": "cancel", "confirm": true])
        #expect(byLabel.isError != .some(true))
        #expect(fixture.pressed.get == [fixture.id(fixture.save)])
    }

    @Test func noDialogReadsClosedAndUnknownRefsAreStale() async throws {
        let fixture = DialogFixture()
        fixture.windows.set([fixture.arrange])
        let registry = ClientDialogRegistry()
        let state = ClientDialogCommands.state(runtime: fixture.runtime, registry: registry)
        #expect(!(try #require(body(state)["open"]?.boolValue)))
        let unknown = await respond(fixture, registry, ["dialog_ref": "dlg_nope", "button": "cancel"])
        #expect(text(unknown).contains("stale_dialog_ref"))
    }
}
