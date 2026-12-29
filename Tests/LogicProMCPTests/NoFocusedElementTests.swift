@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

struct NoFocusedElementTests {
    private final class Fixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        var reads = 0
        let fault: String
        init(_ fault: String = "") { self.fault = fault }

        func runtime() -> AXLogicProElements.Runtime {
            let app = b.element(10), window = b.element(11)
            b.setRole(window, kAXWindowRole as String)
            b.setAttribute(window, kAXTitleAttribute, "Session.logicx - Tracks")
            b.setAttribute(window, kAXSubroleAttribute, kAXStandardWindowSubrole as String)
            b.setAttribute(window, kAXModalAttribute, false)
            b.setAttribute(app, kAXWindowsAttribute, [window])
            b.setAttribute(app, kAXMainWindowAttribute, window)
            b.setAttribute(app, kAXFocusedWindowAttribute, fault == "foreign" ? b.element(12) : window)
            b.setRole(b.element(13), kAXTextFieldRole as String)
            b.setRole(b.element(14), kAXSheetRole as String)
            b.setChildren(window, fault == "sheet" ? [b.element(14)] : [])
            let logic = b.makeLogicRuntime(appElement: app, attributeValueResultHandler: { [self] _, key in
                guard key == kAXFocusedUIElementAttribute as String else { return nil }
                reads += 1
                if (fault == "changed" && reads > 1) || (fault == "moved" && reads > 2) { return .success(b.element(13)) }
                if fault == "cannotComplete" { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                if fault == "invalid" { return .failure(.init(raw: AXError.invalidUIElement.rawValue)) }
                return .failure(.init(raw: AXError.noValue.rawValue))
            }, setAttributeHandler: nil, performActionHandler: nil)
            return .init(logicProPID: { 4242 }, ax: logic.ax, onScreenWindowList: { [self] in
                if fault == "unread" { return nil }
                return fault == "menu" ? [[kCGWindowOwnerPID as String: 4242, kCGWindowNumber as String: 9,
                                           kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel]] : []
            })
        }
    }

    @Test func noValueTwiceAllowsSelectionButDoesNotNameAKeyRecipient() {
        let f = Fixture()
        let runtime = f.runtime()
        #expect(AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime, sendsNoKey: true) == nil)
        #expect(f.reads == 2)
        let refusal = AccessibilityChannel.syntheticKeyFocusRefusal(runtime: runtime)
        #expect(refusal?.extras["focus_guard"] as? String == "no_receiving_area")
        #expect(f.b.setCalls.isEmpty)
    }

    @Test(arguments: ["changed", "sheet", "foreign", "cannotComplete", "invalid", "menu", "unread"])
    func unstableOrUnprovenFocusRefuses(_ fault: String) {
        let f = Fixture(fault)
        let refusal = AccessibilityChannel.textEditorFocusedRefusal(runtime: f.runtime(), sendsNoKey: true)
        #expect(refusal?.extras["focus_guard"] as? String == "focus_unreadable")
        if fault == "changed" { #expect(f.reads == 2) }
        #expect(f.b.setCalls.isEmpty)
    }

    @Test func restorationNeverSetsAnInventedFocus() {
        let f = Fixture()
        let result = AccessibilityChannel.withFocusRestored(runtime: f.runtime()) { .success("{}") }
        #expect(result.message.contains("\"focus_before\":\"none\""))
        #expect(!result.message.contains("focus_restored"))
        #expect(f.b.setCalls.isEmpty)
    }

    @Test func sameWindowWithANewControlIsNotRestored() throws {
        let f = Fixture("moved")
        let runtime = f.runtime()
        let origin = try #require(AccessibilityChannel.markerListOrigin(runtime: runtime, listWasOpen: false))
        #expect(origin.hadNoFocus)
        #expect(!AccessibilityChannel.restoreFocus(origin, runtime: runtime))
        #expect(f.b.setCalls.isEmpty)
    }

    @Test func noFocusStillBelongsToOneProjectWindow() {
        let f = Fixture()
        let runtime = f.runtime()
        let app = f.b.element(10), a = f.b.element(11), b = f.b.element(12)
        f.b.setRole(b, kAXWindowRole as String)
        f.b.setAttribute(b, kAXTitleAttribute, "Other.logicx - Tracks")
        f.b.setAttribute(b, kAXSubroleAttribute, kAXStandardWindowSubrole as String)
        f.b.setAttribute(b, kAXModalAttribute, false)
        f.b.setChildren(b, [])
        func observe(_ first: AXUIElement, _ second: AXUIElement) -> QualificationUIObservation {
            f.b.setAttribute(app, kAXWindowsAttribute, [first, second])
            f.b.setAttribute(app, kAXFocusedWindowAttribute, first)
            f.b.setAttribute(app, kAXMainWindowAttribute, first)
            return QualificationUIInvariants.observeLogic(pid: 4242, cgWindows: [], runtime: runtime.ax)
        }
        let before = observe(a, b), after = observe(b, a)
        #expect(before.focusStatus == 0)
        #expect(after.focusStatus == 0)
        for mode in [QualificationUIInvariants.WindowIdentity.windowServer, .document] {
            let issues = QualificationUIInvariants.violations(before: before, after: after, identity: mode)
            #expect(issues.contains(where: { $0.contains("focus_moved") }))
        }
    }

    @Test func qualificationDistinguishesNoneFromFailedFocus() {
        for (fault, status) in [("", AXError.success), ("changed", AXError.noValue),
                                ("cannotComplete", AXError.cannotComplete)] {
            let f = Fixture(fault)
            let observation = QualificationUIInvariants.observeLogic(pid: 4242, cgWindows: [], runtime: f.runtime().ax)
            #expect(observation.focusStatus == status.rawValue)
            #expect(observation.focus == nil)
        }
    }
}
