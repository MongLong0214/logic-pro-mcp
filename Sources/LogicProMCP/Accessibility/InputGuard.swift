import AppKit
import ApplicationServices
import Foundation

/// Mouse and key events posted at the HID tap go to whatever is there, and so does a key System
/// Events types. When a macOS permission question or another app's window is in front, our click or
/// our Return would answer it. So both questions are asked directly before every event, and a
/// reading that did not succeed counts as no.
struct InputGuard: Sendable {
    /// Why a click at this point would not reach Logic; nil when Logic's window is on top there.
    let pointRefusal: @Sendable (CGPoint) -> String?
    /// Why a key would not reach Logic; nil when Logic owns the keyboard.
    let keyRefusal: @Sendable () -> String?

    static let production = InputGuard(
        pointRefusal: { point in
            pointRefusal(
                at: point,
                windows: CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
                logicPID: ProcessUtils.logicProPID(), ownPID: getpid(),
                isScreenCover: {
                    ["com.apple.notificationcenterui", "com.apple.dock"]
                        .contains(NSRunningApplication(processIdentifier: $0)?.bundleIdentifier)
                },
                receiver: receiver(at:))
        },
        keyRefusal: { keyRefusal(ProcessUtils.keyboardOwnershipObservation()) }
    )

    /// The list is front to back. Every layer counts, because a permission question is not at the
    /// normal one. Only the pointer itself, fully transparent windows and our own are passed over.
    ///
    /// While one notification shows, Notification Center's window covers the whole screen, transparent
    /// but for the banner in its corner (measured on macOS 26.3). The window of a Dock that hides itself
    /// covers it in the same way while the Dock shows (2026-12-31). For these two alone macOS is asked who
    /// has the point: the banner and the Dock itself stay refused, and below them Logic still has to be on top.
    static func pointRefusal(
        at point: CGPoint, windows: [[String: Any]]?, logicPID: pid_t?, ownPID: pid_t,
        isScreenCover: (pid_t) -> Bool = { _ in false }, receiver: (CGPoint) -> pid_t? = { _ in nil }
    ) -> String? {
        guard let windows else { return "the list of windows on screen could not be read" }
        guard let logicPID else { return "Logic Pro is not running" }
        let pointerLayer = Int(CGWindowLevelForKey(.cursorWindow))
        for window in windows {
            guard let owner = ProcessUtils.pidValue(from: window[kCGWindowOwnerPID as String]),
                  let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else {
                return "a window on screen could not be read"
            }
            if owner == ownPID || layer == pointerLayer || !frame.contains(point) { continue }
            if let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha == 0 { continue }
            if owner == logicPID { return nil }
            if isScreenCover(owner), receiver(point) == logicPID { continue }
            let name = window[kCGWindowOwnerName as String] as? String ?? "process \(owner)"
            return "a window of \(name) is on top at that point"
        }
        return "no window is on screen at that point"
    }

    /// The process whose element Accessibility finds at a point of the screen; nil when that did not read.
    private static func receiver(at point: CGPoint) -> pid_t? {
        var element: AXUIElement?, pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
              let element, AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }

    static func keyRefusal(_ seen: ProcessUtils.KeyboardOwnershipObservation) -> String? {
        if seen.isReady, seen.focusRead == .read { return nil }
        if seen.isReady { return "the app that has the keyboard could not be read" }
        return "Logic does not have the keyboard (\(seen.reason.rawValue)"
            + (seen.keyboardOwnerBundleID.map { ", \($0)" } ?? "") + ")"
    }

    /// Posts one key, down and up together, when Logic owns the keyboard.
    func postingKey(_ post: () -> Bool) -> Bool {
        guard InputCutOff.admits(keyRefusal()) else { return false }
        return InputCutOff.sent(post())
    }
}

/// What one tool call sent, and why its input stopped. The first refusal is final for the call: digits
/// typed after a click that was refused would reach Logic as key commands.
final class InputCutOff: @unchecked Sendable {
    @TaskLocal static var current: InputCutOff?

    struct State: Equatable {
        var sent = 0
        var cause: String?
    }

    private let lock = NSLock()
    private var state = State()
    var seen: State { lock.withLock { state } }

    /// True when the event may go out. `refusal` is the guard's answer for this event.
    static func admits(_ refusal: String?) -> Bool {
        guard let current else { return refusal == nil }
        return current.lock.withLock {
            current.state.cause = current.state.cause ?? refusal
            return current.state.cause == nil
        }
    }

    /// `work` for another queue or a detached task, where the task local would be lost.
    static func carried<T>(_ work: @escaping @Sendable () -> T) -> @Sendable () -> T {
        let call = current
        return { $current.withValue(call, operation: work) }
    }

    @discardableResult
    static func sent(_ posted: Bool, count: Int = 1) -> Bool {
        if posted, let current { current.lock.withLock { current.state.sent += count } }
        return posted
    }

    static let whatToDo = "Close or answer what is in front of Logic, then call again."

    /// The answer of a call whose input was refused or cut off: State C when nothing went out, State B
    /// when something did. A result that was read back from Logic stays State A.
    static func answer(_ text: String, for seen: State) -> (text: String, isError: Bool)? {
        guard let cause = seen.cause else { return nil }
        var body = (text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])
            ?? ["message": text]
        body["input_cut_off"] = true
        body["input_cut_off_cause"] = cause
        body["input_events_sent"] = seen.sent
        let confirmed = body["state"] as? String == "A"
        if !confirmed {
            let earlier = (body["hint"] as? String).map { " " + $0 } ?? ""
            body["verified"] = false
            if seen.sent == 0, body["write_attempted"] as? Bool != true {
                body["success"] = false
                body["state"] = "C"
                body["error"] = body["error"] ?? HonestContract.FailureError.logicNotFrontmost.rawValue
                body.removeValue(forKey: "reason")
                body["write_attempted"] = false
                body["hint"] = "No mouse or key event was sent: \(cause). \(whatToDo)\(earlier)"
            } else {
                if body["state"] as? String != "B" || body["success"] as? Bool != false {
                    body["success"] = true
                }
                body["state"] = "B"
                body["reason"] = body["reason"] ?? HonestContract.UncertainReason.readbackUnavailable.rawValue
                if let error = body.removeValue(forKey: "error") { body["stopped_with"] = error }
                body["write_attempted"] = true
                body["safe_to_retry"] = false
                body["hint"] = "The input was cut off after \(seen.sent) mouse or key event(s): \(cause). Logic may be "
                    + "left with an open field, menu or dialog; read its state before anything else. \(whatToDo)\(earlier)"
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
              let encoded = String(data: data, encoding: .utf8) else { return nil }
        return (encoded, !confirmed)
    }
}

/// Keys typed by an AppleScript through System Events. They pass the event guard by, and such a
/// script waits between them, so the same question is asked inside the script before each key.
enum ScriptedKeys {
    static let marker = "LPM_INPUT_CUT"
    /// Ends the script itself: an error could be caught, and the script would go on pressing buttons.
    /// Only a parent that is osascript is ended.
    static let ending = #"do shell script "case \"$(ps -o comm= -p $PPID)\" in osascript|*/osascript) kill $PPID;; esac""#
    private static let keyLine = #"(?m)^([ \t]*)((?:tell [A-Za-z]+ to )?(?:key code|keystroke)\b)"#

    static func holdsKeys(_ source: String) -> Bool {
        source.range(of: keyLine, options: .regularExpression) != nil
    }

    /// Sets `lpmInputCut` when a permission question is open or Logic is not in front.
    static var liveProbe: String {
        """
        tell application "System Events"
            if exists process "UserNotificationCenter" then
                if exists window 1 of process "UserNotificationCenter" then set my lpmInputCut to "a macOS question is open"
            end if
            if my lpmInputCut is "" then
                if not (frontmost of \(LogicProTarget.appleScriptTarget().systemEventsProcessTarget)) then set my lpmInputCut to "Logic is not in front"
            end if
        end tell
        """
    }

    /// A line that types although the pattern does not see it, so no check stands before it. Text in
    /// quotes and comments does not count.
    static func uncheckedKey(in source: String) -> String? {
        source.split(whereSeparator: \.isNewline).map(String.init).first { line in
            let code = line
                .replacingOccurrences(of: #""(?:\\.|[^"\\])*""#, with: "\"\"", options: .regularExpression)
                .replacingOccurrences(of: "--.*$", with: "", options: .regularExpression)
            return code.range(of: #"\b(key code|keystroke|click at)\b"#, options: .regularExpression) != nil
                && line.range(of: keyLine, options: .regularExpression) == nil
        }
    }

    /// The script with the check before each key. After a refusal the script ends.
    static func guarding(_ source: String, probe: String? = nil) -> String {
        guard holdsKeys(source) else { return source }
        return """
        property lpmInputCut : ""
        property lpmKeysSent : 0
        on lpmBeforeKey()
            if my lpmInputCut is "" then
                try
                    \(probe ?? liveProbe)
                on error
                    set my lpmInputCut to "who has the keyboard could not be read"
                end try
            end if
            if my lpmInputCut is not "" then
                log "\(marker):" & (my lpmKeysSent) & ":" & (my lpmInputCut)
                \(ending)
                error "\(marker)"
            end if
            set my lpmKeysSent to (my lpmKeysSent) + 1
        end lpmBeforeKey

        """ + source.replacingOccurrences(of: keyLine, with: "$1my lpmBeforeKey()\n$1$2", options: .regularExpression)
    }

    /// How many keys went out and why the script stopped, from what it logged; nil when it did not.
    static func cutOff(in stderr: String) -> (sent: Int, cause: String)? {
        for line in stderr.split(whereSeparator: \.isNewline) {
            guard let start = line.range(of: marker + ":") else { continue }
            let parts = line[start.upperBound...].split(separator: ":", maxSplits: 1)
            if parts.count == 2, let sent = Int(parts[0]) { return (sent, String(parts[1])) }
        }
        return nil
    }

    /// Before a script with keys starts: Logic is brought forward if it is behind, and has to own the
    /// keyboard then. nil means go.
    static func refusalBeforeStart(
        _ source: String,
        guarded: InputGuard = .production, activate: () -> Bool = { ProcessUtils.activateLogicPro() },
        sleepMicros: (UInt32) -> Void = { usleep($0) }
    ) -> String? {
        if let earlier = InputCutOff.current?.seen.cause { return earlier }
        if let line = uncheckedKey(in: source) { return "a key in the script has no check before it (\(line))" }
        guard var refusal = guarded.keyRefusal() else { return nil }
        guard activate() else { return refusal }
        for _ in 0..<FrontmostGate.maximumActivationPolls {
            sleepMicros(FrontmostGate.activationPollMicros)
            guard let still = guarded.keyRefusal() else { return nil }
            refusal = still
        }
        return refusal
    }

    /// The answer of a script that was not started, or stopped before one of its keys.
    static func refused(sent: Int, cause: String) -> ChannelResult {
        InputCutOff.sent(sent > 0, count: sent)
        _ = InputCutOff.admits(cause)
        return .error(HonestContract.encodeStateC(
            error: .logicNotFrontmost,
            hint: (sent == 0 ? "No key was sent: " : "The input was cut off after \(sent) key(s): ") + "\(cause). "
                + InputCutOff.whatToDo,
            extras: ["input_cut_off": true, "input_cut_off_cause": cause, "input_events_sent": sent,
                     "write_attempted": sent > 0, "safe_to_retry": sent == 0]))
    }

    /// Runs a script that types, for a caller without a channel runtime. Its output, or nil when it did not
    /// end well.
    static func run(_ source: String, timeout: TimeInterval) -> String? {
        if let cause = refusalBeforeStart(source) {
            _ = refused(sent: 0, cause: cause)
            return nil
        }
        guard case let .completed(output) = BoundedProcessRunner.run(
            executable: "/usr/bin/osascript", arguments: ["-e", guarding(source)],
            timeout: timeout, outputLimitBytes: 4 * 1024
        ) else {
            InputCutOff.sent(true)
            return nil
        }
        if let cut = cutOff(in: output.stderr) {
            _ = refused(sent: cut.sent, cause: cut.cause)
            return nil
        }
        InputCutOff.sent(true)
        return output.exitCode == 0 ? output.stdout : nil
    }
}
