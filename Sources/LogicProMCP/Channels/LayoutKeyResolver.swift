import Carbon
import CoreGraphics
import Foundation

/// The one place a character key (letter, digit, punctuation) becomes a virtual key code.
///
/// A virtual key code names a key position, not a character. `kVK_ANSI_M` (46) types `m` on a
/// U.S. layout and `,` on French AZERTY, where posting it opened Go to Position instead of
/// muting (#1939, fr-FR Logic 13, `com.apple.keylayout.French`). Key codes written elsewhere in
/// the code are U.S. positions; every keyboard event is built here, and a character key is posted
/// at the key the CURRENT keyboard layout types that character on, or not at all.
///
/// Text and numbers never come through here as keys: they are posted as Unicode scalars
/// (`AXMouseHelper.typeText`), which no layout changes.
struct LayoutKeyResolver: Sendable {
    /// The character `keyCode` types with no modifier on the current keyboard layout.
    let typedCharacter: @Sendable (CGKeyCode) -> String?
    /// The current keyboard layout's id, for refusals.
    let layoutID: @Sendable () -> String?
    /// When set, each resolution first takes this fresh snapshot of the layout (production).
    var snapshot: (@Sendable () -> LayoutKeyResolver)? = nil

    init(typedCharacter: @escaping @Sendable (CGKeyCode) -> String?, layoutID: @escaping @Sendable () -> String?,
         snapshot: (@Sendable () -> LayoutKeyResolver)? = nil) {
        self.typedCharacter = typedCharacter
        self.layoutID = layoutID
        self.snapshot = snapshot
    }

    enum Resolution: Equatable {
        case key(CGKeyCode)
        case refused(character: Character, layoutID: String?)

        var keyCode: CGKeyCode? {
            if case let .key(code) = self { return code }
            return nil
        }
    }

    /// U.S. ANSI positions of the character keys, and the character each types there.
    static let usKeyCodes: [Character: CGKeyCode] = ([
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "=": kVK_ANSI_Equal, "-": kVK_ANSI_Minus, "]": kVK_ANSI_RightBracket,
        "[": kVK_ANSI_LeftBracket, "'": kVK_ANSI_Quote, ";": kVK_ANSI_Semicolon,
        "\\": kVK_ANSI_Backslash, ",": kVK_ANSI_Comma, "/": kVK_ANSI_Slash, ".": kVK_ANSI_Period,
        "`": kVK_ANSI_Grave,
    ] as [Character: Int]).mapValues { CGKeyCode($0) }

    static let usCharacters: [CGKeyCode: Character] =
        Dictionary(uniqueKeysWithValues: usKeyCodes.map { ($1, $0) })

    /// Keypad keys: Logic binds them apart from the main row (keypad 0 is Stop), so a character
    /// is never moved onto one.
    static let keypadKeyCodes: Set<CGKeyCode> = Set([
        kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus, kVK_ANSI_KeypadClear,
        kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadEnter, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadEquals,
        kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
        kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
    ].map { CGKeyCode($0) })

    /// The key the current layout types `character` on with no modifier: the U.S. position when
    /// it still types it, otherwise the first main-block key that does. Refused when none does
    /// (digits on AZERTY need Shift; letters under a Hangul layout type jamo).
    func keyCode(for character: Character) -> Resolution {
        if let snapshot { return snapshot().keyCode(for: character) }
        let wanted = String(character).lowercased()
        func types(_ code: CGKeyCode) -> Bool { typedCharacter(code)?.lowercased() == wanted }
        if let us = Self.usKeyCodes[Character(wanted)], types(us) { return .key(us) }
        for code in CGKeyCode(0)..<128 where !Self.keypadKeyCodes.contains(code) && types(code) {
            return .key(code)
        }
        return .refused(character: character, layoutID: layoutID())
    }

    /// A key code written as a U.S. position: a character key is resolved against the current
    /// layout, any other key (Return, Escape, arrows, F-keys, keypad, modifiers) is unchanged.
    func keyCode(forUSPosition code: CGKeyCode) -> Resolution {
        guard let character = Self.usCharacters[code] else { return .key(code) }
        return keyCode(for: character)
    }

    /// A U.S. layout: every key types its U.S. character. The default for test runtimes.
    static let us = LayoutKeyResolver(
        typedCharacter: { usCharacters[$0].map(String.init) },
        layoutID: { "com.apple.keylayout.US" }
    )

    /// The current keyboard layout (`TISCopyCurrentKeyboardLayoutInputSource`) read with
    /// `UCKeyTranslate`. Under an input method this is the layout the method types through, the
    /// one Logic matches key commands against. Each read takes one snapshot of the layout's key
    /// map; TIS is read on the main thread when its run loop is serving, and never from two threads
    /// at once (concurrent off-main TIS reads aborted the test process).
    static let production = LayoutKeyResolver(
        typedCharacter: { _ in nil }, layoutID: { nil },
        snapshot: {
            let current = currentLayoutSnapshot()
            return LayoutKeyResolver(
                typedCharacter: { code in current.data.flatMap { translate($0, code) } },
                layoutID: { current.id }
            )
        }
    )

    private static let tisLock = NSLock()

    private static func currentLayoutSnapshot() -> (id: String?, data: Data?) {
        // The lock is taken by whichever thread reads, never held while waiting for the main
        // thread: a caller holding it across `DispatchQueue.main.sync` deadlocks against a main
        // thread that is itself resolving a key.
        let read: () -> (id: String?, data: Data?) = {
            tisLock.lock()
            defer { tisLock.unlock() }
            guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
                return (nil, nil)
            }
            let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
                .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
            let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
                .map { Unmanaged<CFData>.fromOpaque($0).takeUnretainedValue() as Data }
            return (id, data)
        }
        return ProcessUtils.runAppKit(read) ?? read()
    }

    static func translate(_ layoutData: Data, _ keyCode: CGKeyCode) -> String? {
        layoutData.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            var deadKeyState: UInt32 = 0
            var characters = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layout, UInt16(keyCode), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, characters.count, &length, &characters
            )
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }

    /// The refusal failure name `KeyCommandInputSource` reports for a character the layout cannot
    /// type, e.g. `layout_cannot_type:m`.
    static let cannotTypePrefix = "layout_cannot_type:"

    // MARK: - Event construction

    /// The one constructor of a keyboard event for a key code. `usKeyCode` is a U.S. position;
    /// nil when the current layout cannot type its character, so nothing is posted.
    static func keyEvent(
        source: CGEventSource?, usKeyCode: CGKeyCode, keyDown: Bool, resolver: LayoutKeyResolver = .production
    ) -> CGEvent? {
        guard let code = resolver.keyCode(forUSPosition: usKeyCode).keyCode else {
            Log.warn("Key \(usKeyCode) not posted: the current keyboard layout types no such key",
                     subsystem: "cgEvent")
            return nil
        }
        return CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: keyDown)
    }

    /// A keyboard event that carries a Unicode string; the key code is ignored by its receiver.
    static func unicodeEvent(source: CGEventSource?, keyDown: Bool, units: [UniChar]) -> CGEvent? {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else {
            return nil
        }
        var units = units
        event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        return event
    }
}

/// A number as Logic's fields read it: integral values with no separator ("97"), fractional ones
/// with the decimal separator of the locale Logic formats with ("97,5" in fr-FR, "97.5" in en-US).
///
/// Logic follows the system region for its number fields, and this server runs as the same user
/// under the same region, so `Locale.current` is that locale. (A per-app language override changes
/// Logic's UI language, not its region, so it does not move the separator.)
enum FieldNumber {
    static func text(_ value: Double, decimalSeparator: String = Locale.current.decimalSeparator ?? ".") -> String {
        if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
        return String(value).replacingOccurrences(of: ".", with: decimalSeparator)
    }
}
