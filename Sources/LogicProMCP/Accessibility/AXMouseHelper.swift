import CoreGraphics
import Foundation

/// Native CGEvent-based mouse + keyboard helpers for AX elements that
/// require real mouse double-click or typed input — specifically Logic
/// Pro's tempo slider and cycle locator sliders, which expose a
/// double-click-to-edit text overlay that System Events' `click at` /
/// AXPress path does not trigger.
///
/// Why native instead of osascript fallback: earlier attempts spawned
/// `/usr/bin/osascript` per call and leaked one file descriptor each time
/// (see AccessibilityChannel.swift comment at defaultSetTempo). Keeping
/// the double-click + keystroke sequence inside the server process
/// eliminates the FD exhaustion path entirely.
enum AXMouseHelper {
    /// Coordinates the one marker file that this process uses for flagged chords.
    ///
    /// The first `begin` at depth zero calls `arm` with its payload; later begins do not call it.
    /// If arming writes a marker, that payload remains until the depth returns to zero. This
    /// intentionally does not record several in-flight chords. One marker could contain several
    /// records, but recovery that posts several keystrokes is a broader action than this feature's
    /// one best-effort clear attempt.
    ///
    /// Overlapping calls need not end LIFO, so the retained key code can name a call that has
    /// already ended. The recovery event has zero flags: its flags release the modifier state,
    /// not its virtual key code. A key-up naming a stale key still carries that zero-flags clear,
    /// while a key-up for a key nobody holds releases nothing; the stale key makes the recovery
    /// log less accurate, not the modifier-clear attempt less correct.
    ///
    /// `arm` and `disarm` run under this non-recursive `NSLock` and MUST NOT call back into the
    /// chord path; the production `StuckModifierRecovery.arm` and `.disarm` callbacks are file
    /// operations. Holding the lock across `arm` preserves the required arm-before-first-post
    /// ordering.
    final class ChordMarkerNesting: @unchecked Sendable {
        private let lock = NSLock()
        private var depth = 0

        func begin(
            keyCode: CGKeyCode,
            flags: CGEventFlags,
            arm: (CGKeyCode, CGEventFlags) -> Void
        ) {
            lock.lock()
            defer { lock.unlock() }

            if depth == 0 {
                arm(keyCode, flags)
            }
            depth += 1
        }

        func end(disarm: () -> Void) {
            lock.lock()
            defer { lock.unlock() }

            // A zero depth has no marker ownership to release. Logging and returning avoids
            // clearing a marker that another caller wrote while still leaving the imbalance
            // visible without terminating the server.
            guard depth > 0 else {
                Log.warn(
                    "chord marker end without a matching begin — leaving the marker untouched",
                    subsystem: "cgEvent")
                return
            }
            depth -= 1
            if depth == 0 {
                disarm()
            }
        }
    }

    /// Process-wide because all `postFlaggedKeyEvent` calls use the same per-process marker path.
    private static let chordMarkerNesting = ChordMarkerNesting()

    /// Both halves are prepared before custody is finally checked. Once Down
    /// posts, its paired Up completes that same click without an AX read or await.
    struct PreparedMouseClick: @unchecked Sendable {
        let postDown: () -> Bool
        let postUp: () -> Bool
    }

    struct Runtime: @unchecked Sendable {
        let postMouseEvent: @Sendable (CGEventType, CGPoint, Int64) -> Bool
        let prepareMouseClick: @Sendable (CGPoint, Int64) -> PreparedMouseClick?
        let postKeyEvent: @Sendable (CGKeyCode) -> Bool
        let postUnicodeScalar: @Sendable (UniChar) -> Bool
        let sleepMicros: @Sendable (useconds_t) -> Void
        /// Post a key chord WITH modifier flags (e.g. Ctrl+Shift+E). Kept
        /// separate from `postKeyEvent` (bare key) so callers that never need
        /// modifiers stay untouched; defaults to a no-op so existing `Runtime`
        /// constructions compile unchanged. Used by the #106 record-arm path
        /// (Logic's configurable "Toggle Track Record Enable" key command).
        let postFlaggedKeyEvent: @Sendable (CGKeyCode, CGEventFlags) -> Bool
        /// The input source a plain-letter key command is posted through
        /// (`KeyCommandInputSource.withKeyCommandLayout`). Defaults to `.unswitched`, which reads
        /// an ASCII-capable source and selects nothing, so a test runtime never selects a real
        /// input source; `.production` uses TIS.
        let inputSource: KeyCommandInputSource
        /// Whether macOS lets this process post events at all (`CGPreflightPostEventAccess`).
        /// A denied post is discarded silently, so every route that needs one asks this first and
        /// refuses with `post_event_denied` instead of posting into nothing.
        let canPost: @Sendable () -> Bool
        /// The check in front of every event; nil in a test runtime that has none.
        let asking: InputGuard?

        init(
            postMouseEvent: @escaping @Sendable (CGEventType, CGPoint, Int64) -> Bool,
            postKeyEvent: @escaping @Sendable (CGKeyCode) -> Bool,
            postUnicodeScalar: @escaping @Sendable (UniChar) -> Bool,
            sleepMicros: @escaping @Sendable (useconds_t) -> Void,
            postFlaggedKeyEvent: @escaping @Sendable (CGKeyCode, CGEventFlags) -> Bool = { _, _ in false },
            prepareMouseClick: (@Sendable (CGPoint, Int64) -> PreparedMouseClick?)? = nil,
            inputSource: KeyCommandInputSource = .unswitched,
            canPost: @escaping @Sendable () -> Bool = { true },
            asking: InputGuard? = nil
        ) {
            self.asking = asking
            self.canPost = canPost
            self.inputSource = inputSource
            self.postMouseEvent = postMouseEvent
            self.prepareMouseClick = prepareMouseClick ?? { point, count in
                .init(postDown: { postMouseEvent(.leftMouseDown, point, count) },
                      postUp: { postMouseEvent(.leftMouseUp, point, count) })
            }
            self.postKeyEvent = postKeyEvent
            self.postUnicodeScalar = postUnicodeScalar
            self.sleepMicros = sleepMicros
            self.postFlaggedKeyEvent = postFlaggedKeyEvent
        }

        static func keyboardEvents(
            source: CGEventSource?,
            keyCode: CGKeyCode,
            flags: CGEventFlags,
            clearModifiersAfter: Bool = false
        ) -> (down: CGEvent, up: CGEvent, modifierClear: CGEvent?)? {
            guard
                let down = LayoutKeyResolver.keyEvent(source: source, usKeyCode: keyCode, keyDown: true),
                let up = LayoutKeyResolver.keyEvent(source: source, usKeyCode: keyCode, keyDown: false)
            else { return nil }
            down.flags = flags
            up.flags = flags

            guard clearModifiersAfter else { return (down, up, nil) }
            guard let modifierClear = LayoutKeyResolver.keyEvent(
                source: source,
                usKeyCode: keyCode,
                keyDown: false
            ) else { return nil }
            modifierClear.flags = CGEventFlags(rawValue: 0)
            return (down, up, modifierClear)
        }

        /// Attempts to arm a best-effort marker before posting a flagged chord. Arming can fail,
        /// so a marker need not exist; a later start can only use one that remains to attempt a
        /// clear after an interruption. Event construction stays before `arm` so no marker is
        /// attempted when there is no event sequence to post.
        @discardableResult
        static func postChord(
            keyCode: CGKeyCode,
            flags: CGEventFlags,
            arm: (CGKeyCode, CGEventFlags) -> Void,
            disarm: () -> Void,
            post: (CGEvent) -> Void,
            makeEvents: (CGKeyCode, CGEventFlags) -> (down: CGEvent, up: CGEvent, modifierClear: CGEvent?)?,
            markerNesting: ChordMarkerNesting = AXMouseHelper.chordMarkerNesting
        ) -> Bool {
            guard let events = makeEvents(keyCode, flags) else { return false }
            markerNesting.begin(keyCode: keyCode, flags: flags, arm: arm)
            defer { markerNesting.end(disarm: disarm) }
            post(events.down)
            post(events.up)
            if let modifierClear = events.modifierClear {
                post(modifierClear)
            }
            return true
        }

        /// This runtime with `asking` put directly before every event. An up goes out only for a down
        /// that did, and then always: a button must not stay pressed.
        func guarded(by asking: InputGuard) -> Runtime {
            let base = self
            let held = HeldButton()
            return Runtime(
                postMouseEvent: { type, point, count in
                    if type == .leftMouseUp { return held.release() && base.postMouseEvent(type, point, count) }
                    guard InputCutOff.admits(asking.pointRefusal(point)) else { return false }
                    let posted = InputCutOff.sent(base.postMouseEvent(type, point, count), count: type == .leftMouseDown ? 1 : 0)
                    if posted, type == .leftMouseDown { held.press() }
                    return posted
                },
                postKeyEvent: { key in asking.postingKey { base.postKeyEvent(key) } },
                postUnicodeScalar: { scalar in asking.postingKey { base.postUnicodeScalar(scalar) } },
                sleepMicros: base.sleepMicros,
                postFlaggedKeyEvent: { key, flags in asking.postingKey { base.postFlaggedKeyEvent(key, flags) } },
                prepareMouseClick: { point, count in
                    guard let click = base.prepareMouseClick(point, count) else { return nil }
                    let held = HeldButton()
                    return .init(
                        postDown: {
                            guard InputCutOff.admits(asking.pointRefusal(point)) else { return false }
                            let posted = InputCutOff.sent(click.postDown())
                            if posted { held.press() }
                            return posted
                        },
                        postUp: { held.release() && click.postUp() })
                },
                inputSource: base.inputSource,
                canPost: base.canPost,
                asking: asking)
        }

        /// Asked before an operation moves something (the playhead, the selection) for an input that
        /// would then be refused: nil when a click at `point` and a key would reach Logic now. Logic has
        /// up to a second to take the keyboard. A refusal counts as one of the call.
        func refusalBeforeMoving(clickAt point: CGPoint? = nil) -> String? {
            guard let asking else { return nil }
            var cause = asking.keyRefusal()
            for _ in 0..<20 where cause != nil {
                sleepMicros(50_000)
                cause = asking.keyRefusal()
            }
            if cause == nil, let point { cause = asking.pointRefusal(point) }
            _ = InputCutOff.admits(cause)
            return cause
        }

        private final class HeldButton: @unchecked Sendable {
            private let lock = NSLock()
            private var down = false
            func press() { lock.withLock { down = true } }
            func release() -> Bool { lock.withLock { defer { down = false }; return down } }
        }

        static let production = unguarded.guarded(by: .production)

        /// Posts without asking what is in front. For `guarded(by:)` only: `production` and a click on a
        /// Library row, which asks for the row as well.
        static let unguarded = Runtime(
            postMouseEvent: { type, point, clickCount in
                guard CGPreflightPostEventAccess(), OperationTraceContext.admitPhysicalEffect() else { return false }
                let source = CGEventSource(stateID: .combinedSessionState)
                guard let event = CGEvent(
                    mouseEventSource: source,
                    mouseType: type,
                    mouseCursorPosition: point,
                    mouseButton: .left
                ) else { return false }
                event.setIntegerValueField(.mouseEventClickState, value: clickCount)
                event.post(tap: .cghidEventTap)
                return true
            },
            postKeyEvent: { keyCode in
                guard CGPreflightPostEventAccess(), OperationTraceContext.admitPhysicalEffect() else { return false }
                let source = CGEventSource(stateID: .combinedSessionState)
                guard let events = keyboardEvents(
                    source: source,
                    keyCode: keyCode,
                    flags: CGEventFlags(rawValue: 0)
                ) else { return false }
                events.down.post(tap: .cghidEventTap)
                events.up.post(tap: .cghidEventTap)
                return true
            },
            postUnicodeScalar: { scalar in
                guard CGPreflightPostEventAccess(), OperationTraceContext.admitPhysicalEffect() else { return false }
                let source = CGEventSource(stateID: .combinedSessionState)
                guard let down = LayoutKeyResolver.unicodeEvent(source: source, keyDown: true, units: [scalar]),
                      let up = LayoutKeyResolver.unicodeEvent(source: source, keyDown: false, units: [scalar])
                else { return false }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                return true
            },
            sleepMicros: { usleep($0) },
            postFlaggedKeyEvent: { keyCode, flags in
                guard CGPreflightPostEventAccess(), OperationTraceContext.admitPhysicalEffect() else { return false }
                let source = CGEventSource(stateID: .combinedSessionState)
                return postChord(
                    keyCode: keyCode,
                    flags: flags,
                    arm: { StuckModifierRecovery.arm(keyCode: $0, flags: $1) },
                    disarm: { StuckModifierRecovery.disarm() },
                    post: { $0.post(tap: .cghidEventTap) },
                    makeEvents: { keyCode, flags in
                        keyboardEvents(
                            source: source,
                            keyCode: keyCode,
                            flags: flags,
                            clearModifiersAfter: true
                        )
                    }
                )
            },
            prepareMouseClick: { point, clickCount in
                guard CGPreflightPostEventAccess(), OperationTraceContext.admitPhysicalEffect() else { return nil }
                let source = CGEventSource(stateID: .combinedSessionState)
                guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                    mouseCursorPosition: point, mouseButton: .left),
                      let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                    mouseCursorPosition: point, mouseButton: .left) else { return nil }
                down.setIntegerValueField(.mouseEventClickState, value: clickCount)
                up.setIntegerValueField(.mouseEventClickState, value: clickCount)
                return .init(postDown: { down.post(tap: .cghidEventTap); return true },
                             postUp: { up.post(tap: .cghidEventTap); return true })
            },
            inputSource: .production,
            canPost: { CGPreflightPostEventAccess() }
        )
    }

    /// Post a native double-click at the screen point. The two down/up
    /// pairs carry `clickCount = 2` on the second pair so macOS recognises
    /// the sequence as a double-click (single-clicks repeated quickly are
    /// NOT the same thing). Returns true when every down/up event posted, so
    /// callers can fall back to another injector on failure.
    @discardableResult
    static func doubleClick(at point: CGPoint, runtime: Runtime = .production) -> Bool {
        guard runtime.postMouseEvent(.leftMouseDown, point, 1),
              runtime.postMouseEvent(.leftMouseUp, point, 1) else { return false }

        // Inter-click pause must stay well under macOS's system-wide
        // double-click interval (default ~500 ms) — 40 ms is reliable.
        runtime.sleepMicros(40_000)

        return runtime.postMouseEvent(.leftMouseDown, point, 2) && runtime.postMouseEvent(.leftMouseUp, point, 2)
    }

    /// Post a single native left-click at the screen point.
    @discardableResult
    static func click(at point: CGPoint, runtime: Runtime = .production) -> Bool {
        guard runtime.postMouseEvent(.leftMouseDown, point, 1) else { return false }
        runtime.sleepMicros(20_000)
        return runtime.postMouseEvent(.leftMouseUp, point, 1)
    }

    /// Type a number into a focused Logic field as Unicode scalars, which no keyboard layout
    /// changes (#1939: on AZERTY the ANSI digit keys type `ç` and `è`). Only digits, `.`, `,` and
    /// `-` are posted; format the value with `FieldNumber.text` first so the separator is the one
    /// Logic reads. Stops at the first one that is not sent and answers false.
    @discardableResult
    static func typeNumericString(_ s: String, runtime: Runtime = .production) -> Bool {
        for unit in s.utf16 {
            guard let scalar = Unicode.Scalar(unit), "0123456789.,-".unicodeScalars.contains(scalar) else { continue }
            guard runtime.postUnicodeScalar(unit) else { return false }
            runtime.sleepMicros(15_000)
        }
        return true
    }

    /// Post `s` as real keystrokes, ONE UTF-16 code unit at a time. `isCancelled`
    /// is checked immediately BEFORE each unit, so a command deadline firing mid-
    /// string stops posting further units (no new key after the deadline, #413).
    /// Returns true when the whole string was posted, false when cancellation or a
    /// unit that was not sent stopped it part-way so the caller can fail closed.
    @discardableResult
    static func typeText(
        _ s: String,
        runtime: Runtime = .production,
        isCancelled: () -> Bool = { false }
    ) -> Bool {
        for codeUnit in s.utf16 {
            if isCancelled() { return false }
            guard runtime.postUnicodeScalar(codeUnit) else { return false }
            runtime.sleepMicros(12_000)
        }
        return true
    }

    /// Post a Return key tap.
    static func pressReturn(runtime: Runtime = .production) {
        postKey(0x24, runtime: runtime)   // kVK_Return = 0x24
    }

    /// Post an Escape key tap (used to dismiss unwanted popups on error).
    static func pressEscape(runtime: Runtime = .production) {
        postKey(0x35, runtime: runtime)   // kVK_Escape = 0x35
    }

    private static func postKey(_ keyCode: CGKeyCode, runtime: Runtime) {
        _ = runtime.postKeyEvent(keyCode)
    }
}
