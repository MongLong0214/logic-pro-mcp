import ApplicationServices
import Foundation

/// One press, judged by the state it was made for.
///
/// Logic answers some presses as failed although they took (LB-59, #1991), so the answer is
/// recorded and decides nothing. A state that cannot be read before the press means nothing is
/// pressed: the press could as well undo what was asked for.
enum Press {
    struct Outcome: Equatable {
        let before: Bool
        let target: Bool
        let after: Bool?
        /// False when the control already was in the requested state.
        let pressed: Bool
        /// What Accessibility answered when it did not answer success.
        let refusal: String?

        var reached: Bool { after == target }
    }

    /// One press on a control that has no state of its own, a menu item or a sheet's button. Returns what
    /// Accessibility answered when it did not answer success; the caller reads what the press was for.
    @discardableResult
    static func once(_ element: AXUIElement, runtime: AXHelpers.Runtime) -> String? {
        guard case .failure(let error) = AXHelpers.performActionResult(element, kAXPressAction, runtime: runtime) else {
            return nil
        }
        return error.diagnosticLabel
    }

    /// Brings what `read` reports to `desired`, or to the other state when it is nil. Nil when the
    /// state could not be read, and nothing was pressed.
    static func reach(
        _ element: AXUIElement,
        to desired: Bool?,
        within bound: UInt32 = 600_000,
        permittingPress: () -> Bool = { true },
        runtime: AXHelpers.Runtime,
        read: () -> Bool?
    ) -> Outcome? {
        guard let before = read() else { return nil }
        let target = desired ?? !before
        guard before != target else {
            return Outcome(before: before, target: target, after: before, pressed: false, refusal: nil)
        }
        guard permittingPress() else { return nil }
        let refusal = once(element, runtime: runtime)
        var after: Bool?
        _ = ReadbackPoll.until(bound: bound, confirm: false) {
            after = read()
            return after == target
        }
        return Outcome(before: before, target: target, after: after, pressed: true, refusal: refusal)
    }
}
