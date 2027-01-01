import Foundation

/// The label beside a control of the Controls view, and the colon after it. Measured on Logic 13.0.1: the name stays
/// English, the colon is the language's own: `Gain:`, in French `Gain\u{A0}:`, in Chinese `Gain\u{FF1A}`.
enum ParameterLabel {
    static func endsInColon(_ shown: String) -> Bool {
        let last = shown.trimmingCharacters(in: .whitespacesAndNewlines).last
        return last == ":" || last == "\u{FF1A}"
    }

    /// The name alone.
    static func name(_ shown: String) -> String {
        let text = shown.trimmingCharacters(in: .whitespacesAndNewlines)
        return endsInColon(text) ? text.dropLast().trimmingCharacters(in: .whitespacesAndNewlines) : text
    }

    /// The form in which labels are compared, never the one that is told: English Logic's, `Gain:`.
    static func common(_ shown: String) -> String {
        endsInColon(shown) ? name(shown) + ":" : shown
    }

    /// The label as Logic shows it, with the Chinese colon in the form the other languages use, so that a client sees
    /// one form and rows compare and hash alike. Every other label stays exactly as it is shown.
    static func canonical(_ shown: String) -> String {
        shown.trimmingCharacters(in: .whitespacesAndNewlines).last == "\u{FF1A}" ? name(shown) + ":" : shown
    }
}
