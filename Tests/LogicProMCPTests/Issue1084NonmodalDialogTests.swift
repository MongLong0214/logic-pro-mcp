@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// The private read-only 2026-10-05 probe observed a Logic-owned AXWindow,
/// AXDialog subrole, explicit AXModal false and one WindowSharingSessionButton.
/// These injected witnesses do not claim that a native operation succeeded.
@Suite(.serialized)
struct Issue1084NonmodalDialogTests {
    private struct Fixture: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let app: AXUIElement
        let arrange: AXUIElement
        let dialog: AXUIElement
        let button: AXUIElement

        init(modal: AnyObject? = NSNumber(value: false), sharingFirst: Bool = true) {
            app = builder.element(1084_700)
            arrange = builder.element(1084_701)
            dialog = builder.element(1084_702)
            button = builder.element(1084_703)
            builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
            builder.setAttribute(app, kAXWindowsAttribute as String,
                                 sharingFirst ? [dialog, arrange] : [arrange, dialog])
            builder.setAttribute(arrange, kAXRoleAttribute as String, kAXWindowRole as String)
            builder.setAttribute(arrange, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
            builder.setAttribute(arrange, kAXModalAttribute as String, false)
            builder.setChildren(arrange, [])
            builder.setAttribute(dialog, kAXRoleAttribute as String, kAXWindowRole as String)
            builder.setAttribute(dialog, kAXSubroleAttribute as String, kAXDialogSubrole as String)
            builder.setAttribute(dialog, kAXTitleAttribute as String, "Window")
            if let modal { builder.setAttribute(dialog, kAXModalAttribute as String, modal) }
            builder.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(button, kAXTitleAttribute as String, "WindowSharingSessionButton")
            builder.setChildren(dialog, [button])
            builder.setChildren(button, [])
        }

        var runtime: AXLogicProElements.Runtime {
            builder.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: nil)
        }

        func noActions() {
            #expect(builder.setCalls.isEmpty)
            #expect(builder.actionCalls.isEmpty)
        }
    }

    @Test func goToPositionFloatingWindowBlocksOnlyWithPositiveModalEvidence() {
        let cases: [(NSNumber?, Bool)] = [(nil, false), (NSNumber(value: 1), false),
                                         (NSNumber(value: false), false), (NSNumber(value: true), true)]
        for (modal, expected) in cases {
            let f = Fixture(modal: modal)
            f.builder.setAttribute(f.dialog, kAXSubroleAttribute as String, kAXFloatingWindowSubrole as String)
            // Keep numeric 1 distinct from CFBoolean true across the fake AX bridge.
            let runtime = f.builder.makeLogicRuntime(appElement: f.app,
                attributeValueResultHandler: { element, attribute in
                    guard CFEqual(element, f.dialog), attribute == (kAXModalAttribute as String),
                          let modal else { return nil }
                    return .success(modal)
                }, setAttributeHandler: nil, performActionHandler: nil)
            let unrelated = DialogGate { AXLogicProElements.dialogPresent(runtime: runtime) }
            #expect(!unrelated.blocked())
            f.builder.setAttribute(f.dialog, kAXTitleAttribute as String, "Go To Position")
            let gate = DialogGate { AXLogicProElements.dialogPresent(runtime: runtime) }
            let blocked = gate.blocked()
            if expected {
                #expect(blocked)
                #expect(gate.census?.reason == .blockingWindowFound)
                #expect(AXLogicProElements.blockingDialogInfo(runtime: runtime)?.title == "Go To Position")
            } else {
                #expect(AXLogicProElements.blockingDialogInfo(runtime: runtime) == nil)
                #expect(!blocked)
            }
            f.noActions()
        }
    }

    @Test func unreadFloatingModalReportsMissingBitWithoutSuppressingDispatch() async {
        let f = Fixture(modal: nil)
        f.builder.setAttribute(f.dialog, kAXSubroleAttribute as String, kAXFloatingWindowSubrole as String)
        f.builder.setAttribute(f.dialog, kAXTitleAttribute as String, "Go To Position")
        let result = await LogicProServer.runWithDeadline(tool: "logic_transport", command: "record") {
            let gate = DialogGate { AXLogicProElements.dialogPresent(runtime: f.runtime) }
            if gate.blocked() { return gate.refusal(operation: "transport.record") }
            return toolTextResult("continued", isError: false)
        }
        #expect(sharedToolText(result) == "continued")
        let note = result._meta?["dialog_preflight_unread"]?.stringValue ?? ""
        #expect(note.contains("AXModal") && note.contains("Go To Position"))
        f.noActions()
    }

    @Test(arguments: ["create_audio", "create_instrument", "create_drummer", "create_external_midi",
                      "record", "rewind_continuous", "fast_forward_continuous", "rewind", "fast_forward", "toggle_autopunch"])
    func goToPositionStopsDispatchBeforeWrite(command: String) async throws {
        let f = Fixture(modal: NSNumber(value: true))
        f.builder.setAttribute(f.dialog, kAXSubroleAttribute as String, kAXFloatingWindowSubrole as String)
        f.builder.setAttribute(f.dialog, kAXTitleAttribute as String, "Go To Position")
        let check: @Sendable () -> Bool = { AXLogicProElements.dialogPresent(runtime: f.runtime) }
        let result: CallTool.Result
        if command.hasPrefix("create_") {
            result = await TrackDispatcher.handle(command: command, params: [:], router: ChannelRouter(),
                                                  cache: StateCache(), dialogPresent: check)
        } else {
            result = await TransportDispatcher.handle(command: command, params: [:], router: ChannelRouter(),
                                                      cache: StateCache(), dialogPresent: check)
        }
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["failure_stage"] as? String == "preflight_blocking_dialog")
        let attempted = try #require(body["write_attempted"] as? Bool)
        let observed = try #require(body["refusal_names_an_actual_dialog"] as? Bool)
        #expect(!attempted)
        #expect(observed)
        f.noActions()
    }

    @Test(arguments: [true, false])
    func explicitNonmodalDialogDoesNotBlockByItsClass(sharingFirst: Bool) {
        let f = Fixture(sharingFirst: sharingFirst)
        let runtime = f.runtime
        #expect(!AXLogicProElements.isBlockingDialogWindow(f.dialog, runtime: runtime.ax))
        #expect(AXLogicProElements.dialogPresenceReason(runtime: runtime) == .noBlockingWindow)
        #expect(!AXLogicProElements.dialogPresent(runtime: runtime))
        #expect(AXLogicProElements.blockingDialogTarget(runtime: runtime) == nil)
        f.noActions()
    }

    @Test func sharingButtonDoesNotExemptAnActuallyModalDialog() {
        let f = Fixture(modal: NSNumber(value: true))
        let runtime = f.runtime
        #expect(AXLogicProElements.isBlockingDialogWindow(f.dialog, runtime: runtime.ax))
        #expect(AXLogicProElements.dialogPresenceReason(runtime: runtime) == .blockingWindowFound)
        #expect(AXLogicProElements.dialogPresent(runtime: runtime))
        f.noActions()
    }

    enum UnknownModal: CaseIterable, Sendable {
        case absent, numericZero, stringFalse, array, noValue, unsupported, cannotComplete, failure
    }

    @Test(arguments: UnknownModal.allCases)
    func unknownOrMalformedModalDoesNotBecomeExplicitFalse(answer: UnknownModal) {
        let payload: AnyObject?
        switch answer {
        case .numericZero: payload = NSNumber(value: 0)
        case .stringFalse: payload = "false" as NSString
        case .array: payload = [] as NSArray
        default: payload = nil
        }
        let f = Fixture(modal: payload)
        let status: AXError?
        switch answer {
        case .noValue: status = .noValue
        case .unsupported: status = .attributeUnsupported
        case .cannotComplete: status = .cannotComplete
        case .failure: status = .failure
        default: status = nil
        }
        let runtime = f.builder.makeLogicRuntime(appElement: f.app,
            attributeValueResultHandler: { element, attribute in
                guard CFEqual(element, f.dialog), attribute == (kAXModalAttribute as String) else { return nil }
                if let status { return .failure(AXHelpers.AXStatusError(raw: status.rawValue)) }
                // Avoid the fixture builder's Bool bridge turning NSNumber(0)
                // into CFBoolean false before the production reader sees it.
                if case .numericZero = answer { return .success(NSNumber(value: 0)) }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(AXLogicProElements.isBlockingDialogWindow(f.dialog, runtime: runtime.ax))
        #expect(AXLogicProElements.dialogPresent(runtime: runtime))
        f.noActions()
    }

    @Test func nonmodalDialogStillBlocksWhenItHostsASheet() {
        let f = Fixture()
        let sheet = f.builder.element(1084_704)
        f.builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
        f.builder.setChildren(sheet, [])
        f.builder.setChildren(f.dialog, [f.button, sheet])
        #expect(AXLogicProElements.dialogPresenceReason(runtime: f.runtime) == .blockingWindowFound)
        #expect(AXLogicProElements.dialogPresent(runtime: f.runtime))
        f.noActions()
    }

    @Test func nonmodalDialogWithUnreadableChildrenCannotCertifyAbsence() {
        let f = Fixture()
        let runtime = f.builder.makeLogicRuntime(appElement: f.app,
            childrenResultHandler: { element in
                guard CFEqual(element, f.dialog) else { return nil }
                return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
            }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(AXLogicProElements.dialogPresenceReason(runtime: runtime) == .windowChildrenUnreadable)
        #expect(AXLogicProElements.dialogPresent(runtime: runtime))
        f.noActions()
    }

    @Test func nonmodalFirstWindowDoesNotHideALaterModal() throws {
        let f = Fixture()
        let modal = f.builder.element(1084_705)
        f.builder.setAttribute(modal, kAXRoleAttribute as String, kAXWindowRole as String)
        f.builder.setAttribute(modal, kAXSubroleAttribute as String, kAXDialogSubrole as String)
        f.builder.setAttribute(modal, kAXModalAttribute as String, true)
        f.builder.setChildren(modal, [])
        f.builder.setAttribute(f.app, kAXWindowsAttribute as String, [f.dialog, f.arrange, modal])
        let runtime = f.runtime
        #expect(AXLogicProElements.dialogPresenceReason(runtime: runtime) == .blockingWindowFound)
        let target = try #require(AXLogicProElements.blockingDialogTarget(runtime: runtime))
        #expect(CFEqual(target.element, modal))
        f.noActions()
    }
}
