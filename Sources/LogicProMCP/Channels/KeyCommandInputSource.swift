import Carbon
import CoreGraphics
import Foundation

/// The one place a key command bound to a plain letter is posted to Logic through a keyboard
/// layout that types that letter, whatever input source the user has selected.
///
/// Under an input source that is not ASCII-capable (2-Set Korean, Kotoeri, Pinyin) a plain letter
/// key reaches Logic as that source's character and runs no key command. Measured 2026-12-08 on
/// Logic 13.0 (7801), ko UI, 2-Set Korean: `m` and `s` posted after an exclusive track select left
/// Mute and Solo unchanged, while under ABC the same calls landed. Setting the event's Unicode
/// string to the Latin letter did not run the command (2026-09-28, Q, N and X).
///
/// So the key goes out between a verified selection of an ASCII-capable layout and the user's
/// source selected back: `withKeyCommandLayout`. A key that is not a plain letter (Command or
/// Control chords, Return, Tab, Escape, keypad keys) and a source that is already ASCII-capable
/// select nothing.
struct KeyCommandInputSource: Sendable {
    typealias Reading = CGEventChannel.InputSourceReading

    let currentInputSource: @Sendable () -> Reading?
    let asciiCapableLayoutID: @Sendable () -> String?
    let selectInputSource: @Sendable (String) -> Bool
    let layoutLetter: @Sendable (String, CGKeyCode) -> String?
    let layoutIsEnabled: @Sendable (String) -> Bool
    let sleepMicros: @Sendable (useconds_t) -> Void
    let settleMicros: useconds_t
    /// #1939: the current keyboard layout. A key that is not switched is posted only when this
    /// layout types its character; the posting primitive moves it to that layout's key.
    let layoutKeys: LayoutKeyResolver

    init(
        currentInputSource: @escaping @Sendable () -> Reading?,
        asciiCapableLayoutID: @escaping @Sendable () -> String?,
        selectInputSource: @escaping @Sendable (String) -> Bool,
        layoutLetter: @escaping @Sendable (String, CGKeyCode) -> String?,
        layoutIsEnabled: @escaping @Sendable (String) -> Bool,
        sleepMicros: @escaping @Sendable (useconds_t) -> Void,
        settleMicros: useconds_t = CGEventChannel.inputSourceSwitchSettleMicros,
        layoutKeys: LayoutKeyResolver = .us
    ) {
        self.layoutKeys = layoutKeys
        self.currentInputSource = currentInputSource
        self.asciiCapableLayoutID = asciiCapableLayoutID
        self.selectInputSource = selectInputSource
        self.layoutLetter = layoutLetter
        self.layoutIsEnabled = layoutIsEnabled
        self.sleepMicros = sleepMicros
        self.settleMicros = settleMicros
    }

    init(_ runtime: CGEventChannel.Runtime) {
        self.init(
            currentInputSource: runtime.currentInputSource,
            asciiCapableLayoutID: runtime.asciiCapableLayoutID,
            selectInputSource: runtime.selectInputSource,
            layoutLetter: runtime.layoutLetter,
            layoutIsEnabled: runtime.layoutIsEnabled,
            sleepMicros: runtime.sleepMicros,
            settleMicros: runtime.inputSourceSettleMicros,
            layoutKeys: runtime.layoutKeys
        )
    }

    /// TIS, as `CGEventChannel.Runtime.production` reads and selects it.
    static let production = KeyCommandInputSource(CGEventChannel.Runtime.production)

    /// Reads an ASCII-capable source with no id and never selects anything: the default for
    /// runtimes built in tests, so no test selects a real input source.
    static let unswitched = KeyCommandInputSource(
        currentInputSource: { Reading(id: nil, isASCIICapable: true) },
        asciiCapableLayoutID: { nil },
        selectInputSource: { _ in false },
        layoutLetter: { _, _ in nil },
        layoutIsEnabled: { _ in false },
        sleepMicros: { _ in }
    )

    /// A letter key with no Command, Control or Option: the key an input method turns into its
    /// own character (`CGEventChannel.Shortcut.isPlainLetter`).
    static func isPlainLetter(_ keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        CGEventChannel.Shortcut(keyCode: keyCode, flags: flags).isPlainLetter
    }

    /// Whether `withKeyCommandLayout` puts this key through an ASCII-capable layout: a plain letter,
    /// and with `includeControlChords` a letter with Control or Option and no Command (Option-K
    /// opening Key Commands is recorded dead under 2-Set Korean too). Measured 2026-12-08 on
    /// Logic 13.0 (7801) under 2-Set Korean: the track arm chord Control-Shift-E, posted to the HID
    /// event tap, was not observed 3 times in 3, while Control-B posted by the CGEvent channel ran
    /// on 2026-09-27, so Control chords are switched only where a caller asks.
    static func needsASCIILayout(_ keyCode: CGKeyCode, flags: CGEventFlags, includeControlChords: Bool) -> Bool {
        if isPlainLetter(keyCode, flags: flags) { return true }
        return includeControlChords
            && CGEventChannel.Shortcut.letterKeyCodes.contains(keyCode)
            && !flags.intersection([.maskControl, .maskAlternate]).isEmpty
            && !flags.contains(.maskCommand)
    }

    /// What selecting an ASCII-capable layout for one plain letter came to.
    enum Switch {
        /// `layoutID` read back as the current, ASCII-capable source after it was selected.
        case switched(originalID: String, layoutID: String)
        /// Nothing may be posted. `failure` names the step that stopped it; `restore` is the
        /// reading after the user's source was put back, nil when nothing had been selected.
        case refused(failure: String, restore: Restore?)
    }

    /// The input source as read after a switch was undone.
    struct Restore: Sendable {
        /// The reading after the user's source was selected back; nil when it did not read.
        let after: Reading?
        /// The user's source id, which `after` must name.
        let originalID: String

        /// Decided by the reading, not by what `TISSelectInputSource` returned.
        var restored: Bool { after?.id == originalID }
    }

    /// How the key was posted.
    enum Posting: Sendable {
        /// Not a plain letter: no source was read or selected.
        case notALetter
        /// A plain letter under a source that already reads as ASCII-capable: nothing selected.
        case asciiSource(id: String?)
        /// A plain letter posted under `layoutID` in place of `originalID`, then `restore`.
        case switched(originalID: String, layoutID: String, restore: Restore)
    }

    /// Why nothing was posted.
    struct Refusal: Sendable {
        /// The source read before anything was selected; nil when it did not read.
        let source: Reading?
        /// The switch step that stopped it; nil when the source did not read.
        let failure: String?
        let restore: Restore?
    }

    enum Outcome<T> {
        case posted(T, Posting)
        case refused(Refusal)
    }

    /// One switch at a time in this process: a second caller (a Mixer reveal beside a CGEvent
    /// shortcut, say) must not select the user's source back while another caller's key is
    /// between its verified switch and its post.
    private static let switchLock = NSRecursiveLock()

    /// Runs `body` (the post, and any read-back that must see the key handled) under a layout that
    /// types the plain letter `keyCode`, then selects the user's source back and reads it. The
    /// user's source is selected back whether `body` returns or throws (an error or a
    /// cancellation); a throw is rethrown after that.
    ///
    /// `body` runs after the switch and its wait, so it is where a caller re-checks its own target,
    /// focus and frontmost conditions immediately before the post. The switched layout is read
    /// once more directly before `body`; if it is no longer current, nothing is posted.
    func withKeyCommandLayout<T>(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        includeControlChords: Bool = false,
        settleAfter: (T) -> Bool = { _ in true },
        _ body: () throws -> T
    ) rethrows -> Outcome<T> {
        guard Self.needsASCIILayout(keyCode, flags: flags, includeControlChords: includeControlChords) else {
            if let failure = layoutRefusal(keyCode) {
                return .refused(Refusal(source: currentInputSource(), failure: failure, restore: nil))
            }
            return .posted(try body(), .notALetter)
        }
        // Held from the first source read, the ASCII fast path included, through the post and the
        // restore: a source read while another caller has ABC selected would read ABC as the
        // user's and post after that caller restores 2-Set Korean (round 2 review IME-01).
        Self.switchLock.lock()
        defer { Self.switchLock.unlock() }
        guard let source = currentInputSource() else {
            return .refused(Refusal(source: nil, failure: nil, restore: nil))
        }
        guard !source.isASCIICapable else {
            if let failure = layoutRefusal(keyCode) {
                return .refused(Refusal(source: source, failure: failure, restore: nil))
            }
            return .posted(try body(), .asciiSource(id: source.id))
        }
        switch switchToASCIICapableLayout(from: source, keyCode: keyCode) {
        case let .refused(failure, restore):
            return .refused(Refusal(source: source, failure: failure, restore: restore))
        case let .switched(originalID, layoutID):
            sleepMicros(settleMicros)
            guard let still = currentInputSource(), still.id == layoutID, still.isASCIICapable else {
                return .refused(Refusal(source: source, failure: "switch_lost_before_post",
                                        restore: restore(originalID)))
            }
            let value: T
            do {
                value = try body()
            } catch {
                _ = restore(originalID)
                throw error
            }
            // A key that was not posted has nothing for Logic to read before the source goes back.
            if settleAfter(value) { sleepMicros(settleMicros) }
            return .posted(value, .switched(
                originalID: originalID, layoutID: layoutID, restore: restore(originalID)))
        }
    }

    /// #1039: select the ASCII-capable layout for a plain letter whose current source is not
    /// ASCII-capable, and read it back as the current source before anything is posted.
    ///
    /// A source whose id did not read is not switched away from: nothing could select it back.
    /// When the selection does not read back, the user's source is put back (unless the reading
    /// already names it) and the switch is refused.
    ///
    /// From the #1039 review: ASCII-capable does not mean the key types the letter the key map means. TIS can
    /// name Dvorak or AZERTY, where the key for R types P or another letter, and with key-label
    /// assignments that is another command. So the layout must type the U.S. letter on this key,
    /// read from its key map before anything is selected; when TIS's does not, ABC or U.S. is
    /// tried, and when none does, nothing is selected or posted. A candidate must also be
    /// enabled, since only an enabled source can be selected.
    func switchToASCIICapableLayout(from source: Reading, keyCode: CGKeyCode) -> Switch {
        guard let originalID = source.id else {
            return .refused(failure: "source_id_unreadable", restore: nil)
        }
        guard let offered = asciiCapableLayoutID() else {
            return .refused(failure: "no_ascii_capable_layout", restore: nil)
        }
        let candidates = [offered] + CGEventChannel.usLetterLayoutIDs.filter { $0 != offered }
        guard let letter = CGEventChannel.Shortcut.usLetters[keyCode],
              let layoutID = candidates.first(where: {
                  layoutIsEnabled($0) && layoutLetter($0, keyCode) == letter
              }) else {
            return .refused(failure: "layout_types_another_letter", restore: nil)
        }
        let selected = selectInputSource(layoutID)
        let reading = currentInputSource()
        if selected, let reading, reading.id == layoutID, reading.isASCIICapable {
            return .switched(originalID: originalID, layoutID: layoutID)
        }
        let restore = reading?.id == originalID
            ? Restore(after: reading, originalID: originalID)
            : restore(originalID)
        return .refused(failure: selected ? "switch_not_verified" : "select_failed", restore: restore)
    }

    /// #1939: `layout_cannot_type:<character>` when the current keyboard layout types this key's
    /// character on no unmodified main-block key (digits on AZERTY), else nil. A key that is not a
    /// character key (Return, keypad, arrows) is never refused here.
    func layoutRefusal(_ keyCode: CGKeyCode) -> String? {
        guard case let .refused(character, _) = layoutKeys.keyCode(forUSPosition: keyCode) else { return nil }
        return LayoutKeyResolver.cannotTypePrefix + String(character)
    }

    /// Select the user's source again and read whether it is current.
    func restore(_ originalID: String) -> Restore {
        _ = selectInputSource(originalID)
        return Restore(after: currentInputSource(), originalID: originalID)
    }

    /// The source id a reply names: `unreadable` when the source did not read, `unnamed` when its
    /// id did not.
    static func name(_ reading: Reading?) -> String {
        guard let reading else { return "unreadable" }
        return reading.id ?? "unnamed"
    }
}
