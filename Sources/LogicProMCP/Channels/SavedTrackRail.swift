@preconcurrency import ApplicationServices
import Foundation

/// Logic 13 can omit the Hide checkbox entirely. Absence says nothing about
/// visibility. A clean document can instead supply an independent ordered list.
struct SavedTrackRail {
    enum Gap: String, Error, Sendable {
        case save = "Save the project."
        case hidden = "Show hidden tracks."
        case closedStack = "Open the closed track stacks."
        case flat = "Use a flat track list without stacks."
        case order = "Check that the complete track list matches the saved project in order."
        case duplicates = "Give the target track a unique name."
        case timeline = "Fit the full timeline horizontally to verify region coverage."
    }

    static let source = "saved_arrange_order"
    private let document: String
    private let file: URL
    private let modified: Date
    private let names: [String]
    let depths: [Int]
    let types: [TrackType]
    let sourceDigest: String
    private let data: LogicProjectData
    var audioOrder: Bool {
        guard let run = try? data.arrangeRun(), run.count == names.count + 1,
              LogicProjectData.trackStacks(data.arrangeRows(run)).isEmpty else { return false }
        let channels = data.arrangeRows(run).dropLast().compactMap { row -> Int? in
            guard let label = row.label, OfflineOrganize.trackType(forChannel: label) == .audio else { return nil }
            return label.split(separator: " ").last.flatMap { Int($0) }
        }
        return channels.count == names.count && channels == channels.sorted() && Set(channels).count == channels.count
    }
    let indices: [Int]
    var evidence: [Int: [OfflineOrganize.Evidence]] {
        let all = SessionOrganizePlanner.savedEvidence(data)
        var result: [Int: [OfflineOrganize.Evidence]] = [:]
        for (i, index) in indices.enumerated() { result[i] = all[index] }
        return result
    }

    struct Row: Equatable, Sendable {
        let name: String
        var isStackHeader: Bool? = false
        var collapsed: Bool?
        var depth = 0

        static func == (a: Self, b: Self) -> Bool {
            a.name.utf8.elementsEqual(b.name.utf8) && a.isStackHeader == b.isStackHeader
                && a.collapsed == b.collapsed && a.depth == b.depth
        }
    }

    static func visibleRows(saved: [Row], live: [Row]) -> [Int]? {
        let depths = saved.map(\.depth)
        guard depths.first == 0 else { return nil }
        for i in depths.indices.dropFirst() where depths[i] > depths[i - 1] {
            guard depths[i] == depths[i - 1] + 1, saved[i - 1].isStackHeader == true else { return nil }
        }
        var cursor = 0, result: [Int] = []
        for row in live {
            guard saved.indices.contains(cursor), let header = row.isStackHeader,
                  saved[cursor].isStackHeader == header, !row.name.isEmpty,
                  row.name.utf8.elementsEqual(saved[cursor].name.utf8),
                  header ? row.collapsed != nil : row.collapsed != true else { return nil }
            result.append(cursor)
            cursor = row.collapsed == true ? LogicProjectData.spanEnd(depths, cursor) : cursor + 1
        }
        return cursor == saved.count ? result : nil
    }

    static func layout(_ rows: [LogicProjectData.ArrangeRow]) -> [Row] {
        let headers = Set(LogicProjectData.trackStacks(rows).map(\.key))
        return rows.dropLast().map { Row(name: $0.name ?? "", isStackHeader: headers.contains($0.key), depth: $0.depth) }
    }

    static func names(in data: LogicProjectData) -> [String]? {
        decoded(in: data)?.names
    }

    static func decoded(in data: LogicProjectData) -> (names: [String], types: [TrackType])? {
        guard let rail = decodedLayout(in: data),
              rail.rows.allSatisfy({ $0.depth == 0 && $0.isStackHeader == false }) else { return nil }
        return (rail.rows.map(\.name), rail.types)
    }

    static func decodedLayout(in data: LogicProjectData) -> (rows: [Row], types: [TrackType])? {
        guard LogicProjectData.supportedFileFormats.contains(data.fileFormat) else { return nil }
        // Avoid the offline editor's longest-run fallback: require exactly one
        // arrange run contained in a larger mixer run, with consecutive keys.
        let runs = data.trackRuns().filter { $0.count > 1 }
        guard runs.count == 2, let run = try? data.arrangeRun(),
              let mixer = runs.first(where: { $0.count > run.count }),
              Set(run.map { data.rowObject(data.records[$0]) }).isStrictSubset(
                of: Set(mixer.map { data.rowObject(data.records[$0]) })) else { return nil }
        let rows = data.arrangeRows(run)
        guard rows.last?.label == "Output 1-2",
              Set(rows.map(\.objectID)).count == rows.count,
              rows.enumerated().allSatisfy({ $0.offset == $0.element.key }), rows.last?.depth == 0 else { return nil }
        let objects = Dictionary(grouping: data.trackObjects(), by: \.objectID)
        let channels = Dictionary(grouping: data.routedChannels(), by: \.own)
        for row in rows {
            guard let matches = objects[row.objectID], matches.count == 1, let object = matches.first,
                  object.uuid.contains(where: { $0 != 0 }), channels[object.uuid]?.count == 1,
                  row.label != nil else { return nil }
        }
        let names = rows.dropLast().compactMap(\.name)
        // These are the Environment channel labels of the validated object/UUID
        // joins above, never the editable names of the Arrange rows.
        let types = rows.dropLast().map { row -> TrackType in
            guard let label = row.label else { return .unknown }
            return OfflineOrganize.trackType(forChannel: label) ?? .unknown
        }
        return names.count == rows.count - 1 ? (layout(rows), types) : nil
    }

    // Completeness compares sequences including multiplicity. Target identity
    // and name collisions remain the responsibility of the individual operation.
    static func agrees(_ saved: [String], live: [String], edited: Bool?) -> Bool {
        edited == false && !saved.isEmpty && saved.count == live.count
            && zip(saved, live).allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.utf8.elementsEqual($1.utf8) }
    }

    static func edited(_ window: AXUIElement, _ ax: AXHelpers.Runtime) -> Bool? {
        guard let close: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute as String, runtime: ax),
              let value: NSNumber = AXHelpers.getAttribute(close, kAXEditedAttribute as String, runtime: ax),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private static func leaf(_ document: String) -> URL? {
        guard let url = URL(string: document), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              let path = LogicProjectFileReader.validatePath(url.path) else { return nil }
        let alternative = path.bundle.appendingPathComponent("Alternatives/000")
        guard alternative.resolvingSymlinksInPath().path == alternative.path,
              let file = try? OfflineProjectEditor.projectDataURL(path.bundle),
              file.path == alternative.appendingPathComponent("ProjectData").path,
              file.resolvingSymlinksInPath().path == file.path,
              path.leaf.path == alternative.appendingPathComponent("MetaData.plist").path,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return file
    }

    static func read(document: String, window: AXUIElement, ax: AXHelpers.Runtime,
                     reader: LogicProjectFileReader.Runtime, live: [Row]? = nil, count: Int? = nil) -> Self? {
        guard !Task.isCancelled, edited(window, ax) == false, let file = leaf(document),
              let modified = reader.mtime(file),
              let bytes = reader.readPlistData(file), bytes.count <= LogicProjectFileReader.maxPlistBytes,
              let data = try? LogicProjectData(bytes: Array(bytes)), let rail = Self.decodedLayout(in: data),
              count == nil || count == rail.rows.count,
              live != nil || rail.rows.allSatisfy({ $0.depth == 0 && $0.isStackHeader == false }),
              let indices = visibleRows(saved: rail.rows, live: live ?? rail.rows),
              reader.mtime(file) == modified else { return nil }
        return Self(document: document, file: file, modified: modified, names: indices.map { rail.rows[$0].name },
                    depths: indices.map { rail.rows[$0].depth }, types: indices.map { rail.types[$0] },
                    sourceDigest: OfflineOrganize.sha256(data.bytes), data: data, indices: indices)
    }

    // AXChildren includes rows beyond the viewport. Compare the unfiltered list:
    // a repeated handle cannot stand in for two tracks even when names repeat.
    static func holds(_ headers: [AXUIElement], on rail: AXUIElement, ax: AXHelpers.Runtime) -> Bool {
        guard !headers.isEmpty, case .success(let rows) = AXHelpers.childrenResult(rail, runtime: ax),
              rows.elementsEqual(headers, by: { CFEqual($0, $1) }) else { return false }
        return headers.enumerated().allSatisfy { index, header in
            !headers.prefix(index).contains(where: { CFEqual($0, header) })
        }
    }

    /// Synchronous callers have already located a unique rail. A sort supplies
    /// its first name read. Region observations make both reads here.
    static func matchesRail(_ headers: [AXUIElement], in window: AXUIElement, document: String,
                            runtime: AXLogicProElements.Runtime, expectedNames: [String]? = nil) -> Bool {
        let reader = LogicProjectFileReader.Runtime.production
        guard let first = headers.first,
              let rail: AXUIElement = AXHelpers.getAttribute(first, kAXParentAttribute as String, runtime: runtime.ax),
              holds(headers, on: rail, ax: runtime.ax),
              let saved = read(document: document, window: window, ax: runtime.ax, reader: reader) else { return false }
        let plist = saved.file.deletingLastPathComponent().appendingPathComponent("MetaData.plist")
        guard let stamp = reader.mtime(plist), let bytes = reader.readPlistData(plist),
              let fields = try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any],
              let count = fields["NumberOfTracks"] as? Int, count == headers.count, saved.names.count == count else { return false }
        if let expectedNames, !expectedNames.elementsEqual(saved.names, by: { $0.utf8.elementsEqual($1.utf8) }) {
            return false
        }
        var live: [String] = []
        for _ in 0..<(expectedNames == nil ? 2 : 1) {
            live.removeAll(keepingCapacity: true)
            for (header, expected) in zip(headers, saved.names) {
                guard !Task.isCancelled,
                      AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax).isStackHeader == false,
                      AccessibilityChannel.readTrackHideButton(header, in: window, runtime: runtime) != true,
                      case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax),
                      name.utf8.elementsEqual(expected.utf8) else { return false }
                live.append(name)
            }
            guard holds(headers, on: rail, ax: runtime.ax) else { return false }
        }
        guard reader.mtime(plist) == stamp,
              saved.confirms(live, window: window, ax: runtime.ax, reader: reader),
              case .success(.some(let current)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              current.utf8.elementsEqual(document.utf8) else { return false }
        return true
    }

    func confirms(_ live: [String], window: AXUIElement, ax: AXHelpers.Runtime,
                  reader: LogicProjectFileReader.Runtime) -> Bool {
        !Task.isCancelled && Self.leaf(document) == file && reader.mtime(file) == modified
            && Self.agrees(names, live: live, edited: Self.edited(window, ax))
    }
}
