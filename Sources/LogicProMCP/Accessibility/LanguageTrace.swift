#if DEBUG
import ApplicationServices
import Foundation
import os

/// What one English run read from Logic and decided about it, for `Scripts/language_pairs.py` and
/// `LanguageLockstepTests`: they put the text of every other language in its place and ask again.
/// Written only by a debug build with `LPM_LANGUAGE_TRACE=<file>`; each distinct line once.
enum LanguageTrace {
    /// The tool call or resource under way. Reads run on threads of their own, where no task-local value follows them, so
    /// it is one for the whole server. The background poll reads under a name of its own; `BlockingWork` carries that over.
    private static let underWay = OSAllocatedUnfairLock(initialState: "-")
    @TaskLocal static var isPoll = false
    private static var operation: String { isPoll ? "background poll" : underWay.withLock { $0 } }

    static let isOn = output != nil

    private static let output: FileHandle? = {
        guard let path = ProcessInfo.processInfo.environment["LPM_LANGUAGE_TRACE"], !path.isEmpty else { return nil }
        // The runner of the command table writes the name of each row into the same file.
        let file = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        return file < 0 ? nil : FileHandle(fileDescriptor: file)
    }()

    private static let written = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

    /// A text attribute of one element. Role and identifier are those of the first element that showed the text.
    static func read(_ element: AXUIElement, _ attribute: String, _ value: AnyObject?) {
        guard isOn, let text = value as? String, !text.isEmpty,
              attribute != kAXRoleAttribute as String, attribute != kAXSubroleAttribute as String,
              attribute != kAXIdentifierAttribute as String, attribute != "AXDocument" else { return }
        once([operation, attribute, text]) {
            func also(_ name: String) -> String {
                var found: AnyObject?
                guard AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success else { return "" }
                return found as? String ?? ""
            }
            return ["kind": "read", "attribute": attribute, "role": also(kAXRoleAttribute as String),
                    "identifier": also(kAXIdentifierAttribute as String), "text": text]
        }
    }

    static func read(_ element: AXUIElement, _ attributes: [String], _ values: [AnyObject]) {
        guard isOn else { return }
        for (name, value) in zip(attributes, values) { read(element, name, value) }
    }

    /// A comparison with a set of labels and its answer.
    static func decided(_ canonical: String, _ variants: [String], _ mode: String, _ text: String, _ answer: Bool) {
        guard isOn else { return }
        once([operation, canonical, String(variants.hashValue), mode, text]) {
            ["kind": "labels", "canonical": canonical, "variants": variants, "mode": mode, "text": text, "answer": answer]
        }
    }

    /// A shown text on its way into a function that turns it into a value. The test calls the function by `name`.
    static func parses(_ name: String, _ text: String) {
        guard isOn else { return }
        once([operation, name, text]) { ["kind": "parse", "function": name, "text": text] }
    }

    /// Two texts of Logic compared with each other, or one with a string that is no set of labels. Apple's tables do not
    /// say whether both change together, so a row that comes through here runs live in every language.
    static func compared(_ place: String) {
        guard isOn else { return }
        once([operation, "compared", place]) { ["kind": "compared", "place": place] }
    }

    /// Each call, also a repeated one: a row of the command table owns the calls behind its line.
    static func call<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        guard isOn else { return try await body() }
        underWay.withLock { $0 = name }
        defer { underWay.withLock { $0 = "-" } }
        write(["kind": "call"])
        return try await body()
    }

    private static func once(_ key: [String], _ line: () -> [String: Any]) {
        guard written.withLock({ $0.insert(key.hashValue).inserted }) else { return }
        write(line())
    }

    private static func write(_ line: [String: Any]) {
        guard let output else { return }
        var fields = line
        fields["operation"] = operation
        guard var data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let bytes = data
        written.withLock { _ in output.write(bytes) }
    }
}
#endif
