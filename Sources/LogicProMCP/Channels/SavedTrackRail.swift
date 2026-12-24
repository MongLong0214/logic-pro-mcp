@preconcurrency import ApplicationServices
import Foundation

/// Logic 13 can omit the Hide checkbox entirely. Absence says nothing about
/// visibility. A clean document can instead supply an independent ordered list.
struct SavedTrackRail {
    static let source = "saved_arrange_order"
    private let document: String
    private let file: URL
    private let modified: Date
    private let names: [String]

    static func names(in data: LogicProjectData) -> [String]? {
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
              rows.enumerated().allSatisfy({ $0.offset == $0.element.key && $0.element.depth == 0 }),
              LogicProjectData.trackStacks(rows).isEmpty else { return nil }
        let objects = Dictionary(grouping: data.trackObjects(), by: \.objectID)
        let channels = Dictionary(grouping: data.routedChannels(), by: \.own)
        for row in rows {
            guard let matches = objects[row.objectID], matches.count == 1, let object = matches.first,
                  object.uuid.contains(where: { $0 != 0 }), channels[object.uuid]?.count == 1,
                  row.label != nil else { return nil }
        }
        let names = rows.dropLast().compactMap(\.name)
        return names.count == rows.count - 1 ? names : nil
    }

    static func agrees(_ saved: [String], live: [String], edited: Bool?) -> Bool {
        edited == false && !saved.isEmpty && saved.count == live.count && Set(saved).count == saved.count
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
                     reader: LogicProjectFileReader.Runtime) -> Self? {
        guard !Task.isCancelled, edited(window, ax) == false, let file = leaf(document),
              let modified = reader.mtime(file),
              let bytes = reader.readPlistData(file), bytes.count <= LogicProjectFileReader.maxPlistBytes,
              let data = try? LogicProjectData(bytes: Array(bytes)), let names = Self.names(in: data),
              reader.mtime(file) == modified else { return nil }
        return Self(document: document, file: file, modified: modified, names: names)
    }

    /// Synchronous readers have no inspection metadata. Bind the plist to
    /// the same alternative and bracket the live names with the dirty check.
    static func matchesPage(_ headers: [AXUIElement], in window: AXUIElement, document: String,
                            runtime: AXLogicProElements.Runtime, expectedNames: [String]? = nil) -> Bool {
        let reader = LogicProjectFileReader.Runtime.production
        guard let saved = read(document: document, window: window, ax: runtime.ax, reader: reader) else { return false }
        let plist = saved.file.deletingLastPathComponent().appendingPathComponent("MetaData.plist")
        guard let stamp = reader.mtime(plist), let bytes = reader.readPlistData(plist),
              let fields = try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any],
              let count = fields["NumberOfTracks"] as? Int, count == headers.count else { return false }
        var live: [String] = []
        for header in headers {
            guard !Task.isCancelled, AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax).isStackHeader == false,
                  AccessibilityChannel.readTrackHideButton(header, in: window, runtime: runtime) != true,
                  case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax)
            else { return false }
            live.append(name)
        }
        if let expectedNames, !expectedNames.elementsEqual(live, by: { $0.utf8.elementsEqual($1.utf8) }) {
            return false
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
