import CoreGraphics
import CryptoKit
import Foundation

/// The exact assignment label Logic displays after a MIDI Key Command binding settles.
///
/// This value describes the visible label only. It does not prove which MIDI source or
/// port produced the assignment.
struct MIDIKeyCommandAssignment: Equatable, Sendable {
    let cc: UInt8
    let value: UInt8

    static func parse(_ raw: String) -> Self? {
        let fields = raw.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3,
              fields[0] == "CC",
              isASCIIUnsignedDecimal(fields[1]),
              fields[2].first == "(",
              fields[2].last == ")"
        else {
            return nil
        }

        let valueText = fields[2].dropFirst().dropLast()
        guard isASCIIUnsignedDecimal(valueText),
              let cc = UInt8(fields[1]), cc <= 127,
              let value = UInt8(valueText), value <= 127
        else {
            return nil
        }

        return Self(cc: cc, value: value)
    }

    private static func isASCIIUnsignedDecimal(_ text: some StringProtocol) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}

/// Observation of a Key Commands assignment row before source ownership is verified.
enum MIDIKeyCommandBindingObservation: Equatable, Sendable {
    case missing
    case provisional(raw: String)
    case matchingLabelUnverifiedSource(MIDIKeyCommandAssignment)
    case conflicting(MIDIKeyCommandAssignment)
    case unreadable(raw: String?)
    /// The control-surface column lists Controller Assignments from another surface preset
    /// (default install, MCU: "Click (+6)", "Record (+6)", "User Switch B"). `count` is how many
    /// assignments the label stands for: "<name> (+N)" is N+1, a bare "User Switch X" is 1, and a
    /// bare count ("8", shown while Learn holds a new empty assignment) is that count.
    /// A Learn adds our assignment beside them; it does not replace the column.
    case otherSurfaceAssignment(raw: String, count: Int)
}

/// Resolves one filtered Key Commands result without treating a global Y value as
/// row identity. Both layouts require a unique command, column and matching
/// vertical band. Outline cells must also belong to the same AX row.
enum MIDIKeyCommandSurfaceResolver {
    /// Exact labels selected for the Logic UI locale by the caller. The resolver
    /// deliberately has no English fallback: an unsupported locale must refuse
    /// before it can associate or mutate a row.
    struct Labels: Equatable {
        let commandNames: Set<String>
        let controlSurfaceColumnTitles: Set<String>
    }

    struct Cell: Equatable {
        enum Role: Equatable {
            case searchField
            case textField
            case staticText
            case outlineCommand(Int)
            case outlineValue(Int)
            case outlineHeader
            case other

            var isOutline: Bool {
                switch self {
                case .outlineCommand, .outlineValue, .outlineHeader: return true
                default: return false
                }
            }
        }

        let id: Int
        let role: Role
        let text: String?
        let frame: CGRect?
    }

    enum Resolution: Equatable {
        case resolved(
            commandCellID: Int,
            assignmentCellID: Int,
            observation: MIDIKeyCommandBindingObservation
        )
        case commandUnavailable
        case ambiguousCommand
        case columnUnavailable
        case assignmentUnavailable
        case ambiguousAssignment
        case geometryUnreadable

        var isResolved: Bool {
            if case .resolved = self { return true }
            return false
        }
    }

    static func resolve(
        entry: MIDIKeyCommandBindingCatalog.Entry,
        labels: Labels,
        cells: [Cell]
    ) -> Resolution {
        guard !labels.commandNames.isEmpty,
              !labels.controlSurfaceColumnTitles.isEmpty else {
            return .commandUnavailable
        }
        let commands = cells.filter { cell in
            switch cell.role {
            case .textField, .outlineCommand:
                return normalizedCommand(cell.text).map(labels.commandNames.contains) == true
            default: return false
            }
        }
        guard !commands.isEmpty else { return .commandUnavailable }
        guard commands.count == 1, let command = commands.first else {
            return .ambiguousCommand
        }

        let headers = cells.filter { cell in
            cell.role == (command.role.isOutline ? .outlineHeader : .staticText)
                && cell.text.map(labels.controlSurfaceColumnTitles.contains) == true
        }
        guard headers.count == 1, let header = headers.first else {
            return .columnUnavailable
        }
        guard let commandFrame = validFrame(command.frame),
              let headerFrame = validFrame(header.frame) else {
            return .geometryUnreadable
        }

        let assignmentRole: Cell.Role
        if case .outlineCommand(let row) = command.role {
            guard commandFrame.maxX <= headerFrame.minX else { return .geometryUnreadable }
            assignmentRole = .outlineValue(row)
        } else {
            assignmentRole = .staticText
        }
        let assignments = cells.filter { cell in
            guard cell.role == assignmentRole,
                  cell.id != header.id,
                  let frame = validFrame(cell.frame)
            else { return false }
            return headerFrame.minX <= frame.midX
                && frame.midX <= headerFrame.maxX
                && sameRowBand(commandFrame, frame)
        }
        guard !assignments.isEmpty else { return .assignmentUnavailable }
        guard assignments.count == 1, let assignment = assignments.first else {
            return .ambiguousAssignment
        }

        return .resolved(
            commandCellID: command.id,
            assignmentCellID: assignment.id,
            observation: MIDIKeyCommandBindingCatalog.observe(
                rawLabel: assignment.text,
                expected: entry
            )
        )
    }

    private static func normalizedCommand(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        if text.hasSuffix("*") {
            text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func validFrame(_ frame: CGRect?) -> CGRect? {
        guard let frame,
              frame.origin.x.isFinite,
              frame.origin.y.isFinite,
              frame.width.isFinite,
              frame.height.isFinite,
              frame.width > 0,
              frame.height > 0 else { return nil }
        return frame
    }

    private static func sameRowBand(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        lhs.minY == rhs.minY && lhs.maxY == rhs.maxY
    }
}

/// The deliberately small set of bindings that setup automation may reason about.
///
/// A matching label remains source-unverified and therefore cannot make the MIDI Key
/// Commands channel ready. Source/port verification belongs to the later setup slice.
struct MIDIKeyCommandBindingCatalog {
    struct Entry: Codable, Equatable, Sendable {
        let operation: String
        let commandName: String
        let cc: UInt8
        let channel: UInt8
        let value: UInt8
    }

    static let entries: [Entry] = [
        Entry(
            operation: "transport.toggle_metronome",
            commandName: AXLocalePolicy.metronomeClickKeyCommandName.canonical,
            cc: 98,
            channel: 16,
            value: 127
        ),
    ]

    // Inspection is broader than the list eligible for functional verification.
    // Adding a query must never grant a command a route through the MIDI channel.
    private struct Query: Sendable {
        let operation: String
        let cc: UInt8
        let names: [String: String]
    }

    private static let queries: [Query] = [
        Query(operation: "transport.toggle_cycle", cc: 72, names: cycleNames),
        Query(operation: "edit.undo", cc: 30, names: AXLocaleValues.midiCommandUndo),
        Query(operation: "edit.redo", cc: 31, names: AXLocaleValues.midiCommandRedo),
        Query(operation: "edit.cut", cc: 32, names: AXLocaleValues.midiCommandCut),
        Query(operation: "edit.copy", cc: 33, names: AXLocaleValues.midiCommandCopy),
        Query(operation: "edit.paste", cc: 34, names: AXLocaleValues.midiCommandPaste),
        Query(operation: "edit.select_all", cc: 35, names: AXLocaleValues.midiCommandSelectAll),
        Query(operation: "edit.split", cc: 95, names: AXLocaleValues.midiCommandSplit),
        Query(operation: "edit.join", cc: 43, names: AXLocaleValues.midiCommandJoin),
        Query(operation: "edit.bounce_in_place", cc: 37, names: AXLocaleValues.midiCommandBounceInPlace),
    ]

    private static let cycleNames: [String: String] = {
        var names: [String: String] = [:]
        for (locale, format) in AXLocaleValues.midiCommandToggleFormat {
            guard let noun = AXLocaleValues.midiCommandCycleMode[locale],
                  format.components(separatedBy: "%@").count == 2 else { continue }
            names[locale] = format.replacingOccurrences(of: "%@", with: noun)
        }
        return names
    }()

    // Reserved for observation only. A routed mapping here would permit direct
    // execution before a region target and a readback contract exist.
    private static let regionQueries: [Query] = [
        Query(operation: "region.toggle_loop", cc: 80, names: AXLocaleValues.midiCommandRegionLoop),
        Query(operation: "region.set_start_to_playhead", cc: 81, names: AXLocaleValues.midiCommandRegionStart),
        Query(operation: "region.set_end_to_playhead", cc: 82, names: AXLocaleValues.midiCommandRegionEnd),
    ]

    static let checkEntries = entries + (queries + regionQueries).map {
        Entry(operation: $0.operation, commandName: $0.names["en-US"] ?? "",
              cc: $0.cc, channel: 16, value: 127)
    }

    static func searchQuery(for entry: Entry, locale: String?) -> String? {
        guard checkEntries.contains(entry), !entry.commandName.isEmpty else { return nil }
        let language = locale ?? "en-US"
        if entries.contains(entry) { return AXLocalePolicy.metronomeSearchNames[language] }
        return (queries + regionQueries).first { $0.operation == entry.operation }?.names[language]
    }


    static func disagreements(with mapping: [String: UInt8]) -> [String] {
        checkEntries.compactMap { entry in
            if regionQueries.contains(where: { $0.operation == entry.operation }) {
                guard mapping[entry.operation] == nil, !mapping.values.contains(entry.cc) else {
                    return "\(entry.operation): inspection-only operation or CC \(entry.cc) already mapped"
                }
                return nil
            }
            guard mapping[entry.operation] != entry.cc else { return nil }
            let actual = mapping[entry.operation].map(String.init) ?? "missing"
            return "\(entry.operation): catalog=\(entry.cc), mapping=\(actual)"
        }
    }

    static func observe(rawLabel: String?, expected: Entry) -> MIDIKeyCommandBindingObservation {
        guard let rawLabel else { return .unreadable(raw: nil) }
        guard !rawLabel.isEmpty else { return .missing }

        if isProvisional(rawLabel) {
            return .provisional(raw: rawLabel)
        }
        // Live 2026-12-19: with other assignments listed, arming Learn adds an empty one and the
        // column shows only the count ("Click (+6)" -> "8"). "1" is the same state with none before.
        if rawLabel.count <= 3, rawLabel.allSatisfy({ $0.isASCII && $0.isNumber }),
           let count = Int(rawLabel), count >= 2 {
            return .otherSurfaceAssignment(raw: rawLabel, count: count)
        }

        // "<label> (+N)": the first assignment plus N more.
        var head = Substring(rawLabel)
        var count = 1
        if rawLabel.hasSuffix(")"), let open = rawLabel.range(of: " (+", options: .backwards) {
            let digits = rawLabel[open.upperBound..<rawLabel.index(before: rawLabel.endIndex)]
            if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
               let extra = Int(digits), extra > 0, extra < 1_000 {
                head = rawLabel[..<open.lowerBound]
                count = extra + 1
            }
        }
        guard let assignment = MIDIKeyCommandAssignment.parse(String(head)) else {
            guard isOtherSurfaceAssignment(head, hasCount: count > 1) else { return .unreadable(raw: rawLabel) }
            return .otherSurfaceAssignment(raw: rawLabel, count: count)
        }

        guard assignment.cc == expected.cc, assignment.value == expected.value else {
            return .conflicting(assignment)
        }

        return .matchingLabelUnverifiedSource(assignment)
    }

    /// Only the label shapes seen on a default install: "User Switch <A-Z>", or any non-empty
    /// name carrying a "(+N)" count ("Click (+6)", "Record (+6)").
    private static func isOtherSurfaceAssignment(_ head: Substring, hasCount: Bool) -> Bool {
        if hasCount { return !head.trimmingCharacters(in: .whitespaces).isEmpty && head != "1" }
        let prefix = "User Switch "
        guard head.hasPrefix(prefix) else { return false }
        let letter = head.dropFirst(prefix.count)
        return letter.count == 1 && letter.first.map { $0.isASCII && $0.isUppercase } == true
    }

    private static func isProvisional(_ raw: String) -> Bool {
        raw == "1"
    }
}

/// The last verified set is diagnostic history. No routing decision reads this file.
struct MIDIKeyCommandBindingHistory: Sendable {
    static let port = "LogicProMCP-KeyCmd-Internal"
    struct Identity: Codable, Equatable, Sendable {
        let bundleID: String
        let logicVersion: String
        let presetSHA256: String
    }

    static let standard = Self(url: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LogicProMCP/midi-key-commands.json")) {
        // Fingerprint the effective saved command table, never the staged reference file.
        guard let app = LogicProTarget.runningApplication(),
              let id = app.bundleIdentifier, let url = app.bundleURL,
              let version = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty,
              let commands = CFPreferencesCopyAppValue("KeyCommands" as CFString, id as CFString) as? [String: Any],
              !commands.isEmpty,
              let data = try? PropertyListSerialization.data(fromPropertyList: commands, format: .xml, options: 0)
        else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Identity(bundleID: id, logicVersion: version, presetSHA256: digest)
    }

    let url: URL
    let identity: @Sendable () -> Identity?
    private struct Record: Codable {
        let identity: Identity
        let port: String
        let bindings: [MIDIKeyCommandBindingCatalog.Entry]
    }

    var operations: Set<String> {
        guard let current = identity(),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size <= 64 * 1024,
              let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.identity == current, record.port == Self.port else { return [] }
        return Set(MIDIKeyCommandBindingCatalog.entries.compactMap { entry in
            record.bindings.contains(entry) ? entry.operation : nil
        })
    }

    func save(_ verified: Set<String>, for current: Identity) throws {
        let bindings = MIDIKeyCommandBindingCatalog.entries.filter { verified.contains($0.operation) }
        let data = try JSONEncoder().encode(Record(identity: current, port: Self.port, bindings: bindings))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
