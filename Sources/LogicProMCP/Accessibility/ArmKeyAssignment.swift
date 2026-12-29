import CoreGraphics
import Foundation

/// The key Logic has assigned to "Toggle Track Record Enable", read from the key command table it saves in its
/// preferences. Logic ships Control-R for it, but on this Mac that chord can be gone or belong to another command, so
/// `tracks.arm` posts the assigned key and no other (#2042).
enum ArmKeyAssignment: Equatable, Sendable {
    case chord(CGKeyCode, CGEventFlags)
    /// The table was read and gives the command no key.
    case unassigned
    /// No table, or a key this server cannot post.
    case unreadable

    /// The command's number in that table, the same in the ten languages Logic ships
    /// (docs/observations/2026-09-28-1028-the-arm-key-setup-types-each-languages-own-command-name.json).
    static let command = "593"

    /// Logic's modifier bits, checked against the chords Apple documents.
    private static let modifiers: [(bit: Int, flag: CGEventFlags)] = [
        (1, .maskShift), (4, .maskControl), (8, .maskAlternate), (32, .maskCommand)
    ]

    /// The chord Logic ships for the command (docs/canon/web/logicpro-key-commands/main-window-tracks.table.html).
    static let shipped = Self.chord(LayoutKeyResolver.usKeyCodes["r"]!, .maskControl)

    /// A Logic that was never closed keeps no table yet. While it names one of its own presets, untouched, it uses the keys
    /// it ships, and Control-R arms a track (13.0.1, 12-29). With a touched preset and no table Control-R did nothing.
    static func usesShippedKeys(preset: String?, touched: Bool?) -> Bool {
        guard touched == false, let preset, preset.contains(".app/Contents/Resources/Key Commands/") else { return false }
        return !(preset as NSString).lastPathComponent.contains("Pro Tools")
    }

    static func read(_ table: [String: Any]?, usesShippedKeys: Bool = false, layout: LayoutKeyResolver = .production) -> Self {
        guard let table else { return usesShippedKeys ? shipped : .unreadable }
        guard !table.isEmpty else { return .unreadable }
        guard let raw = table[command] else { return .unassigned }
        guard let entry = raw as? [String: Any], let bits = entry["Modifier"] as? Int,
              let key = entry["Key"] as? Int, let byPosition = entry["Flags"] as? Int,
              bits & ~modifiers.reduce(0, { $0 | $1.bit }) == 0 else { return .unreadable }
        let flags = modifiers.reduce(into: CGEventFlags()) { if bits & $1.bit != 0 { $0.insert($1.flag) } }
        switch byPosition {
        case 0:   // learned by key label: the character the key types
            guard let scalar = UnicodeScalar(key),
                  let code = LayoutKeyResolver.usKeyCodes[Character(scalar)] else { return .unreadable }
            return .chord(code, flags)
        case 1:   // learned by key position: a key code, usable where the layout step leaves it as it is
            guard let code = CGKeyCode(exactly: key), layout.keyCode(forUSPosition: code) == .key(code) else {
                return .unreadable
            }
            return .chord(code, flags)
        default: return .unreadable
        }
    }

    static let production: @Sendable () -> Self = {
        guard let id = LogicProTarget.runningApplication()?.bundleIdentifier else { return .unreadable }
        CFPreferencesAppSynchronize(id as CFString)
        func saved(_ key: String) -> CFPropertyList? { CFPreferencesCopyAppValue(key as CFString, id as CFString) }
        let table = saved("KeyCommands")
        if table != nil, table as? [String: Any] == nil { return .unreadable }
        return read(table as? [String: Any], usesShippedKeys: usesShippedKeys(
            preset: saved("lastSelectedKeyCommandsPath") as? String, touched: saved("lastSelectedKeyCommandsTouched") as? Bool))
    }
}
