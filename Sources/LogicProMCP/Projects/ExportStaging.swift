import Foundation

/// The record of one export, written before the press. Its place follows from project and target, so a later
/// call, also of another server, can tell what became of the export: never sent, sent and nothing there,
/// being written, finished, or unclear.
///
/// Logic remembers the folder it wrote into and opens its next panel there, so it writes where the caller
/// wants the result: a bounce into the destination under a name of its own, stems into a new folder there.
struct ExportStaging: Sendable {
    /// What of the project decides the result. Any save changes the files; `unsaved` is Logic's own mark.
    struct ProjectState: Codable, Equatable, Sendable {
        var files: [String: [Int64]]
        var unsaved: Bool?

        static func read(_ project: String, unsaved: Bool?) -> ProjectState {
            let alternatives = (project as NSString).appendingPathComponent("Alternatives")
            var files: [String: [Int64]] = [:]
            for name in (try? FileManager.default.contentsOfDirectory(atPath: alternatives)) ?? [] {
                var info = stat()
                guard lstat("\(alternatives)/\(name)/ProjectData", &info) == 0 else { continue }
                files[name] = [info.st_size, Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec), Int64(bitPattern: info.st_ino)]
            }
            return ProjectState(files: files, unsaved: unsaved)
        }
    }

    struct Intent: Codable, Equatable, Sendable {
        let project: String
        let target: String
        let asked: [String: String]
        var state: ProjectState
        var settings: BounceSettings?
        /// Logic's Cycle state before this export changed it.
        var cycleBefore: Bool?
        /// When the one press was due; written right before it.
        var sent: Date?
    }

    enum Finding: Equatable {
        case nothing
        /// Logic is idle and made no file: the export may be sent.
        case notDone(Intent)
        case running
        /// Sent moments ago: Logic shows nothing for a moment after the press. Seconds until that is over.
        case justSent(Int)
        case finished(Intent, files: [String])
        case unclear(String)
    }

    /// The folder the panel must show.
    let folder: String
    let record: String
    /// The one file of a bounce; nil for stems, whose new folder is all theirs.
    let file: String?

    static func bounce(project: String, target: String) -> ExportStaging {
        let folder = (target as NSString).deletingLastPathComponent
        let key = [URL(fileURLWithPath: project).standardizedFileURL.path, target].joined(separator: "\u{0}")
        let hash = key.precomposedStringWithCanonicalMapping.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        let name = folder + "/lpmcp-bounce-" + String(format: "%016llx", hash)
        return .init(folder: folder, record: name + ".json", file: name + "." + (target as NSString).pathExtension)
    }

    /// The first folder of the project's name that is new, or that holds the record of this project's export.
    static func stems(project: String, destination: String) -> ExportStaging {
        let name = ((project as NSString).lastPathComponent as NSString).deletingPathExtension + " stems"
        for number in 1... {
            let folder = (destination as NSString).appendingPathComponent(number == 1 ? name : "\(name) \(number)")
            let staging = ExportStaging(folder: folder, record: folder + "/lpmcp-export.json", file: nil)
            if !FileManager.default.fileExists(atPath: folder) { return staging }
            if let intent = staging.readIntent(), AppleScriptChannel.projectPathsMatch(intent.project, project) { return staging }
        }
        preconditionFailure("unreachable")
    }

    /// `incomplete` says why the files are not the whole result, or nil.
    func look(
        asked: [String: String], state: ProjectState, exporting: Bool, incomplete: (Intent, [String]) -> String?
    ) -> Finding {
        guard let files = files() else { return .unclear("\(folder) could not be read") }
        guard let intent = readIntent() else {
            if files.isEmpty, !FileManager.default.fileExists(atPath: record) { return .nothing }
            return .unclear("there is a result or a record of an earlier export, but no readable record")
        }
        if exporting { return .running }
        if files.isEmpty {
            let left = intent.sent.map { 30 - Int(Date().timeIntervalSince($0)) } ?? 0
            return left > 0 ? .justSent(left) : .notDone(intent)
        }
        guard intent.sent != nil else { return .unclear("there is a file, but its export was never sent") }
        guard intent.asked == asked else { return .unclear("an earlier export with other settings left a result") }
        // Logic marks the project as changed by a stem export itself, not by a bounce.
        guard intent.state.unsaved == false, intent.state.files == state.files, file == nil || state.unsaved == false else {
            return .unclear("an earlier export left a result, but the project had unsaved changes or was changed or saved since")
        }
        if let reason = incomplete(intent, files) { return .unclear("an earlier result is not proved complete: \(reason)") }
        return .finished(intent, files: files)
    }

    func files() -> [String]? {
        if let file { return FileManager.default.fileExists(atPath: file) ? [file] : [] }
        guard FileManager.default.fileExists(atPath: folder) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: folder))?
            .map { (folder as NSString).appendingPathComponent($0) }.filter { $0 != record }.sorted()
    }

    /// What a caller removes to export again.
    var leftovers: String { file.map { "\($0) and \(record)" } ?? folder }

    func readIntent() -> Intent? {
        (try? Data(contentsOf: URL(fileURLWithPath: record))).flatMap { try? JSONDecoder().decode(Intent.self, from: $0) }
    }

    func write(_ intent: Intent) throws {
        if file == nil, !FileManager.default.fileExists(atPath: folder) {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        }
        try JSONEncoder().encode(intent).write(to: URL(fileURLWithPath: record), options: .atomic)
    }

    /// Removes the record, and the stem folder when it is empty.
    func close() {
        unlink(record)
        if file == nil { rmdir(folder) }
    }

    // MARK: Files

    /// Why a file is not proved to be written to its end, or nil. Its size must hold still between two reads.
    static func unfinished(_ path: String, pause: (TimeInterval) -> Void) -> String? {
        let name = (path as NSString).lastPathComponent
        guard let before = identity(path) else { return "\(name) is not a readable file" }
        pause(0.5)
        guard identity(path) == before else { return "\(name) is still changing" }
        if case .failure(let error) = PCMFileHeader.read(path: path) { return "\(name): \(error)" }
        return nil
    }

    static func identity(_ path: String) -> [Int64]? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0 else { return nil }
        return [Int64(info.st_dev), Int64(bitPattern: info.st_ino), info.st_size, Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
    }

    /// Gives a finished file its name. Without `replace` the volume itself refuses a name that is taken.
    static func rename(_ file: String, to target: String, replace: Bool) -> String? {
        guard renamex_np(file, target, replace ? 0 : UInt32(RENAME_EXCL)) != 0 else { return nil }
        switch errno {
        case EEXIST: return "a file is already at \(target); nothing was overwritten"
        case ENOTSUP: return "this volume cannot rename without the risk of replacing another file"
        default: return "it could not be renamed: \(String(cString: strerror(errno)))"
        }
    }
}
