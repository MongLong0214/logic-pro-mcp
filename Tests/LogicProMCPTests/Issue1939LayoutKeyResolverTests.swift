import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

/// #1939: character keys resolve against the current keyboard layout, or are refused.
private func layout(_ id: String, _ table: [CGKeyCode: String]) -> LayoutKeyResolver {
    LayoutKeyResolver(typedCharacter: { table[$0] }, layoutID: { id })
}

private let usTable: [CGKeyCode: String] = LayoutKeyResolver.usCharacters.mapValues { String($0) }

/// French AZERTY (`com.apple.keylayout.French`), unmodified: A/Q and Z/W swapped, M at the U.S.
/// semicolon key, the U.S. M key types a comma, and the digit row types symbols.
private let azertyTable: [CGKeyCode: String] = usTable.merging([
    0: "q", 12: "a", 6: "w", 13: "z", 41: "m", 46: ",", 43: ";", 47: ":", 44: "=",
    26: "è", 25: "ç", 29: "à",
]) { _, new in new }

/// 2-Set Korean, as a layout: letter keys type jamo, digits stay digits.
private let koreanTable: [CGKeyCode: String] = usTable.merging([
    46: "ㅡ", 1: "ㄴ", 0: "ㅁ", 14: "ㄷ", 15: "ㄱ",
]) { _, new in new }.filter { !($0.value.first?.isASCII == true && $0.value.first!.isLetter) }

private let us = layout("com.apple.keylayout.US", usTable)
private let azerty = layout("com.apple.keylayout.French", azertyTable)
private let korean = layout("com.apple.inputmethod.Korean.2SetKorean", koreanTable)

@Test func usLayoutResolvesMuteSoloAndDigitsToTheirANSIKeys() {
    #expect(us.keyCode(for: "m") == .key(46))
    #expect(us.keyCode(for: "s") == .key(1))
    #expect(us.keyCode(for: "9") == .key(25))
    #expect(us.keyCode(for: "7") == .key(26))
    #expect(LayoutKeyResolver.us.keyCode(forUSPosition: 46) == .key(46))
}

@Test func azertyMovesMuteToItsMKeyAndRefusesUnshiftedDigits() {
    #expect(azerty.keyCode(for: "m") == .key(41))
    #expect(azerty.keyCode(forUSPosition: 46) == .key(41))  // the old mute key typed ','
    #expect(azerty.keyCode(for: "s") == .key(1))
    #expect(azerty.keyCode(for: "a") == .key(12))
    #expect(azerty.keyCode(for: ",") == .key(46))
    #expect(azerty.keyCode(for: "9") == .refused(character: "9", layoutID: "com.apple.keylayout.French"))
    #expect(azerty.keyCode(for: "7") == .refused(character: "7", layoutID: "com.apple.keylayout.French"))
}

@Test func koreanLayoutRefusesLettersAndKeepsDigits() {
    let id = "com.apple.inputmethod.Korean.2SetKorean"
    #expect(korean.keyCode(for: "m") == .refused(character: "m", layoutID: id))
    #expect(korean.keyCode(for: "s") == .refused(character: "s", layoutID: id))
    #expect(korean.keyCode(for: "9") == .key(25))
}

@Test func layoutIndependentKeysAreUnchanged() {
    for code: CGKeyCode in [36, 53, 48, 51, 123, 124, 122, 82, 76, 65] {
        #expect(azerty.keyCode(forUSPosition: code) == .key(code))
        #expect(korean.keyCode(forUSPosition: code) == .key(code))
    }
}

@Test func keypadIsNeverAStandInForACharacter() {
    // Only the keypad types '9' here: posting keypad 9 would run a Logic keypad command.
    let keypadOnly = layout("x", [92: "9"])
    #expect(keypadOnly.keyCode(for: "9") == .refused(character: "9", layoutID: "x"))
}

@Test func fieldNumbersUseNoSeparatorWhenIntegralAndTheLocaleSeparatorOtherwise() {
    #expect(FieldNumber.text(97, decimalSeparator: ",") == "97")
    #expect(FieldNumber.text(97.0, decimalSeparator: ".") == "97")
    #expect(FieldNumber.text(97.5, decimalSeparator: ",") == "97,5")
    #expect(FieldNumber.text(97.5, decimalSeparator: ".") == "97.5")
    #expect(FieldNumber.text(120.25, decimalSeparator: ",") == "120,25")
    #expect(FieldNumber.text(97.5, decimalSeparator: Locale(identifier: "fr_FR").decimalSeparator!) == "97,5")
    #expect(FieldNumber.text(97.5, decimalSeparator: Locale(identifier: "en_US").decimalSeparator!) == "97.5")
}

@Test func keyCommandUnderAZERTYRefusesACharacterTheLayoutCannotType() {
    let source = KeyCommandInputSource(
        currentInputSource: { .init(id: "com.apple.keylayout.French", isASCIICapable: true) },
        asciiCapableLayoutID: { nil }, selectInputSource: { _ in false },
        layoutLetter: { _, _ in nil }, layoutIsEnabled: { _ in false }, sleepMicros: { _ in },
        layoutKeys: azerty
    )
    var posted = 0
    // M posts (the primitive moves it to the AZERTY M key).
    if case .posted = source.withKeyCommandLayout(keyCode: 46, flags: [], { posted += 1 }) {} else {
        Issue.record("M refused under AZERTY")
    }
    // A digit key command cannot be typed unshifted under AZERTY: refused, nothing posted.
    guard case let .refused(refusal) = source.withKeyCommandLayout(keyCode: 25, flags: [], { posted += 1 }) else {
        Issue.record("9 posted under AZERTY"); return
    }
    #expect(refusal.failure == "layout_cannot_type:9")
    #expect(posted == 1)
}

@Test func typedTempoGoesOutAsUnicodeNotKeyCodes() {
    final class Box: @unchecked Sendable { var keys: [CGKeyCode] = []; var units: [UniChar] = [] }
    let box = Box()
    let runtime = AXMouseHelper.Runtime(
        postMouseEvent: { _, _, _ in true },
        postKeyEvent: { box.keys.append($0); return true },
        postUnicodeScalar: { box.units.append($0); return true },
        sleepMicros: { _ in }
    )
    AXMouseHelper.typeNumericString(FieldNumber.text(97, decimalSeparator: ","), runtime: runtime)
    #expect(box.units == Array("97".utf16))
    #expect(box.keys.isEmpty)
}
