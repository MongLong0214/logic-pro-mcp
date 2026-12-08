import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

/// The window list read 2026-12-09 with loginwindow's Force Quit Applications window on screen and
/// Logic active: front to back at layers 0 and 8, loginwindow at 8, then Logic and two other apps at 0.
/// An M posted at the HID tap muted Logic's selected track and a second M unmuted it.
@Suite struct ForeignModalPanelKeyboardOwnerTests {
    static let logic: pid_t = 37247, loginwindow: pid_t = 80292
    static var windows: [[String: Any]] { [
        [kCGWindowOwnerPID as String: 80292, kCGWindowLayer as String: 8, kCGWindowName as String: "응용 프로그램 강제 종료"],
        [kCGWindowOwnerPID as String: 37247, kCGWindowLayer as String: 0, kCGWindowName as String: "H - 트랙"],
        [kCGWindowOwnerPID as String: 81466, kCGWindowLayer as String: 0],
        [kCGWindowOwnerPID as String: 51624, kCGWindowLayer as String: 0],
    ] }
    static func bundle(_ pid: pid_t) -> String? { pid == logic ? "com.apple.logic10" : "com.apple.loginwindow" }
    static func promptBundle(_ id: String) -> (pid_t) -> String? { { $0 == logic ? "com.apple.logic10" : id } }

    @Test func foreignModalPanelIsNotTheOwnerWhileLogicIsFocused() throws {
        let o = ProcessUtils.keyboardOwnershipObservation(
            windows: Self.windows, focusedApplicationPID: Self.logic, bundleIDForPID: Self.bundle)
        #expect(o.reason == .logicOwnsKeyboard)
        let owner = try #require(LogicOnScreenWindows.keyboardOwnerIsLogic(
            Self.windows, logicPID: Self.logic, focusedApplicationPID: Self.logic, bundleIDForPID: Self.bundle))
        #expect(owner)
    }

    @Test func foreignModalPanelOwnsTheKeyboardWhenItsAppIsFocused() {
        let o = ProcessUtils.keyboardOwnershipObservation(
            windows: Self.windows, focusedApplicationPID: Self.loginwindow, bundleIDForPID: Self.bundle)
        #expect(o.reason == .keyboardOwnerNotLogic)
    }

    @Test func foreignModalPanelOwnsTheKeyboardWhenFocusIsUnread() {
        let o = ProcessUtils.keyboardOwnershipObservation(
            windows: Self.windows, focusedApplicationPID: nil, bundleIDForPID: Self.bundle)
        #expect(o.reason == .keyboardOwnerNotLogic)
    }

    /// A permission or authentication prompt in the Force Quit window's place keeps the keyboard
    /// with Logic focused, and so does an owner whose bundle does not read.
    @Test(arguments: ["com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent",
                      "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent"])
    func promptAgentKeepsTheKeyboardWhileLogicIsFocused(bundle: String) throws {
        let o = ProcessUtils.keyboardOwnershipObservation(
            windows: Self.windows, focusedApplicationPID: Self.logic, bundleIDForPID: Self.promptBundle(bundle))
        #expect(o.reason == .keyboardOwnerNotLogic)
        #expect(o.keyboardOwnerPID == Self.loginwindow)
        let owner = try #require(LogicOnScreenWindows.keyboardOwnerIsLogic(
            Self.windows, logicPID: Self.logic, focusedApplicationPID: Self.logic,
            bundleIDForPID: Self.promptBundle(bundle)))
        #expect(!owner)
    }

    @Test func unreadOwnerBundleKeepsTheKeyboardWhileLogicIsFocused() {
        let o = ProcessUtils.keyboardOwnershipObservation(
            windows: Self.windows, focusedApplicationPID: Self.logic,
            bundleIDForPID: { $0 == Self.logic ? "com.apple.logic10" : nil })
        #expect(o.reason == .keyboardBundleUnavailable)
    }
}
