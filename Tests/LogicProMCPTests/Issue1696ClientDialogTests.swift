@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// #1696: `system.dialog_state` / `system.dialog_respond` against a fake AX tree shaped like Logic's
// close-with-unsaved-changes dialog: a top-level AXDialog window whose AXDefaultButton is Save and
// whose AXCancelButton is Cancel, with Don't Save as the third button.
//
// Labels are Korean on purpose: roles must come from the two AX attributes, so nothing here may
// depend on what a button says.

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var get: T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ new: T) { lock.lock(); value = new; lock.unlock() }
}

private struct DialogFixture {
    let builder: FakeAXRuntimeBuilder
    let runtime: AXLogicProElements.Runtime
    let dialog: AXUIElement
    let replacement: AXUIElement
    let message: AXUIElement
    let save: AXUIElement
    let dontSave: AXUIElement
    let cancel: AXUIElement
    /// The windows Logic lists; tests swap the dialog out or replace it.
    let windows: Box<[AXUIElement]>
    let pressed: Box<[Int]>

    var pressedIDs: [Int] { pressed.get }
}

private func makeFixture(labels: [String] = ["저장", "저장하지 않음", "취소"],
                         messageText: String = "‘Fixture’ 문서의 변경 사항을 저장하겠습니까?",
                         pressCloses: Bool = true) -> DialogFixture {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1)
    let dialog = builder.element(2)
    let replacement = builder.element(3)
    let arrange = builder.element(4)
    let message = builder.element(10)
    let group = builder.element(11)

    builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
    builder.setAttribute(arrange, kAXRoleAttribute as String, kAXWindowRole as String)
    builder.setAttribute(arrange, kAXModalAttribute as String, false)
    builder.setAttribute(arrange, kAXTitleAttribute as String, "Fixture - 트랙")

    func buttons(base: Int) -> [AXUIElement] {
        labels.enumerated().map { offset, label in
            let button = builder.element(base + offset)
            builder.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(button, kAXTitleAttribute as String, label)
            return button
        }
    }
    for (window, base) in [(dialog, 100), (replacement, 200)] {
        builder.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(window, kAXSubroleAttribute as String, kAXDialogSubrole as String)
        builder.setAttribute(window, kAXModalAttribute as String, true)
        builder.setAttribute(window, kAXTitleAttribute as String, "")
        let made = buttons(base: base)
        builder.setAttribute(window, kAXDefaultButtonAttribute as String, made[0])
        builder.setAttribute(window, kAXCancelButtonAttribute as String, made[2])
        if CFEqual(window, dialog) {
            builder.setChildren(window, [message, group])
            builder.setChildren(group, made)
        } else {
            let text = builder.element(210)
            builder.setAttribute(text, kAXRoleAttribute as String, kAXStaticTextRole as String)
            builder.setAttribute(text, kAXValueAttribute as String, messageText)
            builder.setChildren(window, [text] + made)
        }
    }
    builder.setAttribute(message, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(message, kAXValueAttribute as String, messageText)
    builder.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)

    let windows = Box<[AXUIElement]>([arrange, dialog])
    let pressed = Box<[Int]>([])
    let dialogButtons = (100...102).map { builder.element($0) }
    let runtime = builder.makeLogicRuntime(
        appElement: app,
        attributeValueHandler: { element, attribute in
            guard attribute == (kAXWindowsAttribute as String), CFEqual(element, app) else { return nil }
            return AnyObject??.some(windows.get as NSArray)
        },
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            guard action == (kAXPressAction as String) else { return false }
            pressed.set(pressed.get + [builder.elementID(element)])
            if pressCloses, dialogButtons.contains(where: { CFEqual($0, element) }) {
                windows.set([arrange])
            }
            return true
        }
    )
    return DialogFixture(
        builder: builder, runtime: runtime, dialog: dialog, replacement: replacement, message: message,
        save: dialogButtons[0], dontSave: dialogButtons[1], cancel: dialogButtons[2],
        windows: windows, pressed: pressed
    )
}

private func body(_ result: CallTool.Result) -> [String: Value] {
    guard case .object(let object)? = result.structuredContent else { return [:] }
    return object
}

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { return text } else { return nil } }.joined()
}

private func ref(_ result: CallTool.Result) -> String {
    body(result)["dialog_ref"]?.stringValue ?? ""
}

private func respond(_ fixture: DialogFixture, _ registry: ClientDialogRegistry,
                     _ params: [String: Value]) async -> CallTool.Result {
    await ClientDialogCommands.respond(
        params: params, runtime: fixture.runtime, registry: registry, closeDeadline: .milliseconds(300)
    )
}

@Suite("Issue1696 client dialog state and respond")
struct Issue1696ClientDialogTests {
    @Test func stateReportsRolesFromAXAttributesAndLabelsAsShown() throws {
        let fixture = makeFixture()
        let result = ClientDialogCommands.state(runtime: fixture.runtime, registry: ClientDialogRegistry())
        let object = body(result)
        #expect(result.isError != .some(true))
        #expect(try #require(object["open"]?.boolValue))
        #expect(object["owner"]?.stringValue == "window")
        #expect(object["message"]?.stringValue == "‘Fixture’ 문서의 변경 사항을 저장하겠습니까?")
        #expect(!ref(result).isEmpty)
        guard case .array(let buttons)? = object["buttons"] else {
            Issue.record("no buttons array"); return
        }
        let pairs = buttons.compactMap { value -> [String]? in
            guard case .object(let b) = value else { return nil }
            return [b["label"]?.stringValue ?? "", b["role"]?.stringValue ?? "",
                    String(b["requires_confirm"]?.boolValue ?? false)]
        }
        #expect(pairs == [["저장", "default", "false"], ["저장하지 않음", "destructive", "true"], ["취소", "cancel", "false"]])
    }

    @Test func rolesFollowTheAttributesNotTheText() throws {
        // English words on the wrong elements: the element AXCancelButton names is still the cancel.
        let fixture = makeFixture(labels: ["Cancel", "Save", "Don't Save"])
        let object = body(ClientDialogCommands.state(runtime: fixture.runtime, registry: ClientDialogRegistry()))
        guard case .array(let buttons)? = object["buttons"] else { Issue.record("no buttons"); return }
        let roles = buttons.compactMap { value -> String? in
            guard case .object(let b) = value else { return nil }
            return b["role"]?.stringValue
        }
        #expect(roles == ["default", "destructive", "cancel"])
    }

    @Test func noDialogReadsClosed() throws {
        let fixture = makeFixture()
        fixture.windows.set([fixture.builder.element(4)])
        let object = body(ClientDialogCommands.state(runtime: fixture.runtime, registry: ClientDialogRegistry()))
        #expect(!(try #require(object["open"]?.boolValue)))
        #expect(object["dialog_ref"] == nil)
    }

    @Test func destructiveWithoutConfirmIsRefusedAndNothingIsPressed() async throws {
        let fixture = makeFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        let byRole = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("destructive")])
        #expect(try #require(byRole.isError))
        #expect(text(byRole).contains("confirmation_required"))
        let byLabel = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("저장하지 않음"),
                                                        "confirm": .bool(false)])
        #expect(text(byLabel).contains("confirmation_required"))
        #expect(fixture.pressedIDs.isEmpty)
    }

    @Test func destructiveWithConfirmPressesThatElementAndReadsTheDialogClosed() async throws {
        let fixture = makeFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("destructive"),
                                                       "confirm": .bool(true)])
        #expect(result.isError != .some(true))
        #expect(try #require(body(result)["dialog_closed"]?.boolValue))
        #expect(fixture.pressedIDs == [fixture.builder.elementID(fixture.dontSave)])
    }

    @Test func cancelByLabelNeedsNoConfirm() async throws {
        let fixture = makeFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("취소")])
        #expect(result.isError != .some(true))
        #expect(fixture.pressedIDs == [fixture.builder.elementID(fixture.cancel)])
    }

    @Test func aReplacedDialogWithTheSameContentIsStale() async throws {
        let fixture = makeFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        fixture.windows.set([fixture.builder.element(4), fixture.replacement])
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("cancel")])
        #expect(try #require(result.isError))
        #expect(text(result).contains("stale_dialog_ref"))
        #expect(fixture.pressedIDs.isEmpty)
    }

    @Test func theSameElementWithAChangedMessageIsStale() async throws {
        let fixture = makeFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        fixture.builder.setAttribute(fixture.message, kAXValueAttribute as String, "다른 질문")
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("cancel")])
        #expect(text(result).contains("stale_dialog_ref"))
        #expect(fixture.pressedIDs.isEmpty)
    }

    @Test func aClosedDialogAnUnknownRefAndAUsedRefAreStale() async throws {
        let fixture = makeFixture()
        let registry = ClientDialogRegistry()
        let unknown = await respond(fixture, registry, ["dialog_ref": .string("dlg_nope"), "button": .string("cancel")])
        #expect(text(unknown).contains("stale_dialog_ref"))

        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        let first = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("cancel")])
        #expect(first.isError != .some(true))
        let reused = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("cancel")])
        #expect(text(reused).contains("stale_dialog_ref"))
        #expect(fixture.pressedIDs.count == 1)
    }

    @Test func anUnknownButtonIsRefused() async throws {
        let fixture = makeFixture()
        let registry = ClientDialogRegistry()
        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("Don't Save"),
                                                       "confirm": .bool(true)])
        #expect(text(result).contains("button_not_found"))
        #expect(fixture.pressedIDs.isEmpty)
    }

    @Test func aPressThatLeavesTheDialogOpenIsNotSuccess() async throws {
        let fixture = makeFixture(pressCloses: false)
        let registry = ClientDialogRegistry()
        let dialogRef = ref(ClientDialogCommands.state(runtime: fixture.runtime, registry: registry))
        let result = await respond(fixture, registry, ["dialog_ref": .string(dialogRef), "button": .string("default")])
        #expect(try #require(result.isError))
        #expect(!(try #require(body(result)["dialog_closed"]?.boolValue)))
    }
}
