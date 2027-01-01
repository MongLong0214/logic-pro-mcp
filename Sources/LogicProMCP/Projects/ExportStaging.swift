import Foundation

/// The record of one export, written before the press. Its place follows from project and target, so a later
/// call, also of another server, can tell what became of the export: never sent, sent and nothing there,
/// being written, finished, or unclear.
///
/// Logic writes to the remembered folder. Only closed UUID outputs are delivered into staging.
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
        var outputToken: String?
        var delivered: [String: [Int64]]?
    }

    enum Finding: Equatable {
        case nothing
        /// Logic is idle and made no file: the export may be sent.
        case notDone(Intent)
        case running
        case resume(Intent, ExportCapture.Source)
        /// Sent moments ago: Logic shows nothing for a moment after the press. Seconds until that is over.
        case justSent(Int)
        case finished(Intent, files: [String])
        case unclear(String)
    }

    /// The caller-side staging folder.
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

    var sourceRecord: String { record + ".source" }

    func removeSourceRecord(for token: String?) {
        guard let token, let data = try? Data(contentsOf: URL(fileURLWithPath: sourceRecord)),
              let source = try? JSONDecoder().decode(ExportCapture.Source.self, from: data),
              source.token == token else { return }
        unlink(sourceRecord)
    }

    /// `incomplete` says why the files are not the whole result, or nil.
    func look(
        asked: [String: String], state: ProjectState, exporting: Bool, incomplete: (Intent, [String]) -> String?
    ) -> Finding {
        guard let files = files() else { return .unclear("\(folder) could not be read") }
        guard let intent = readIntent() else {
            if files.isEmpty, !FileManager.default.fileExists(atPath: sourceRecord), !FileManager.default.fileExists(atPath: record) { return .nothing }
            return .unclear("there is a result or a record of an earlier export, but no readable record")
        }
        if exporting { return .running }
        let source = (try? Data(contentsOf: URL(fileURLWithPath: sourceRecord))).flatMap {
            try? JSONDecoder().decode(ExportCapture.Source.self, from: $0)
        }
        if files.isEmpty {
            let left = intent.sent.map { 30 - Int(Date().timeIntervalSince($0)) } ?? 0
            if let token = intent.outputToken {
                guard intent.sent != nil, let source, source.token == token, !source.files.isEmpty else {
                    return .unclear("Logic's output \(token) was not collected")
                }
                if source.files.keys.allSatisfy({ path in
                    var info = stat()
                    return lstat(path, &info) != 0 && errno == ENOENT &&
                        stat((path as NSString).deletingLastPathComponent, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                }) {
                    return left > 0 ? .justSent(left) : .notDone(intent)
                }
            } else { return left > 0 ? .justSent(left) : .notDone(intent) }
        }
        guard intent.sent != nil else { return .unclear("there is a file, but its export was never sent") }
        guard intent.asked == asked else { return .unclear("an earlier export with other settings left a result") }
        // Logic marks the project as changed by a stem export itself, not by a bounce.
        guard intent.state.unsaved == false, intent.state.files == state.files, file == nil || state.unsaved == false else {
            return .unclear("an earlier export left a result, but the project had unsaved changes or was changed or saved since")
        }
        if files.isEmpty, let source { return .resume(intent, source) }
        guard let proof = intent.delivered, proof.count == files.count,
              files.allSatisfy({ proof[$0] != nil && proof[$0] == Self.identity($0) }) else {
            return .unclear("the staged files do not match a verified delivery")
        }
        if let reason = incomplete(intent, files) { return .unclear("an earlier result is not proved complete: \(reason)") }
        return .finished(intent, files: files)
    }

    func files() -> [String]? {
        if let file { return FileManager.default.fileExists(atPath: file) ? [file] : [] }
        guard FileManager.default.fileExists(atPath: folder) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: folder))?
            .map { (folder as NSString).appendingPathComponent($0) }.filter { $0 != record && $0 != sourceRecord }.sorted()
    }

    /// What a caller removes to export again.
    var leftovers: String {
        let extra = FileManager.default.fileExists(atPath: sourceRecord) ? ", " + sourceRecord : ""
        return file.map { "\($0) and \(record)" + extra } ?? folder
    }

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
        removeSourceRecord(for: readIntent()?.outputToken)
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

/// LB-195: observe the exact UUID while Logic owns the descriptor. Never
/// enumerate the remembered directory or infer a path from the panel title.
final class ExportCapture: @unchecked Sendable {
    struct Source: Codable, Equatable, Sendable {
        let token: String
        let pid: pid_t
        let files: [String: [Int64]]
        let directory: [Int64]?
        /// When the export was sent for, in seconds since 1970. Absent in records before 3.24.0.
        var began: Double?
    }

    let token: String
    func snapshot() -> Source? {
        queue.sync {
            _ = sample()
            guard !seen.isEmpty else { return nil }
            return Source(token: token, pid: pid, files: seen, directory: directory, began: began)
        }
    }
    private let queue = DispatchQueue(label: "LogicProMCP.exportFiles")
    private let timer: DispatchSourceTimer
    private let pid: pid_t
    private var seen: [String: [Int64]] = [:]
    private var directory: [Int64]?
    private let began: Double?

    func bindFolder(_ path: String) throws {
        var info = stat()
        guard (path as NSString).lastPathComponent == token,
              lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw ExportPanel.Refusal(stage: "new_folder_unverified", hint: "Cannot identify " + path)
        }
        queue.sync { directory = [Int64(info.st_dev), Int64(bitPattern: info.st_ino)] }
    }

    func ownsFolder(_ path: String) -> Bool {
        var info = stat()
        guard (path as NSString).lastPathComponent == token, lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { return false }
        return queue.sync { directory == [Int64(info.st_dev), Int64(bitPattern: info.st_ino)] }
    }

    init(pid: pid_t, resuming source: Source? = nil) throws {
        token = source?.token ?? "LPM-" + UUID().uuidString
        if let source {
            guard source.pid == pid, token.hasPrefix("LPM-"), UUID(uuidString: String(token.dropFirst(4))) != nil else {
                throw CocoaError(.fileReadUnknown)
            }
            seen = source.files
            directory = source.directory
        }
        began = source == nil ? Date().timeIntervalSince1970 : source?.began
        self.pid = pid
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(8))
        timer.setEventHandler { [weak self] in _ = self?.sample() }
        guard source != nil || (sample() && seen.isEmpty) else {
            timer.cancel()
            timer.resume()
            throw ExportPanel.Refusal(stage: "output_tracking_unavailable", hint: "Cannot read Logic’s open files before Save.")
        }
        timer.resume()
    }

    func stop() { timer.cancel() }
    deinit { stop() }

    // Only on queue after timer start. True means every matching file is closed.
    private func sample() -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 128)
        let count = list.withUnsafeMutableBytes { buf in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count))
        }
        guard count > 0, Int(count) < list.count * stride, Int(count) % stride == 0 else { return false }
        var closed = true
        for fd in list.prefix(Int(count) / stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            var data = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout.size(ofValue: data))
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &data, size) == size else {
                if errno != EBADF && errno != ENOENT { closed = false }
                continue
            }
            let path: String? = withUnsafeBytes(of: &data.pvip.vip_path) { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                      raw.contains(0), strstr(base, token) != nil else { return nil }
                return String(validatingCString: base)
            }
            guard let path else { continue }
            let stat = data.pvip.vip_vi.vi_stat
            guard stat.vst_mode & S_IFMT == S_IFREG else { continue }
            closed = false
            // Only Logic's own descriptors are listed: a second file under this name is Logic's too.
            seen[path] = [Int64(Int32(bitPattern: stat.vst_dev)), Int64(bitPattern: stat.vst_ino)]
        }
        return closed
    }

    /// LB-203: when a bounce converts, Logic ends it by putting another file in the place of the one it wrote
    /// first, faster than the samples can see it open. The name holds a UUID made for this export, so the file
    /// under it is the result when it is ours, a single name, and younger than the export. The caller still
    /// waits for it to stand still and reads its header.
    private func isLateResult(_ path: String) -> Bool {
        var info = stat()
        guard let began, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid() else { return false }
        // Logic gives the converted file a birth time in whole seconds: 11:39:21.0 for one begun at 11:39:21.4.
        return Double(info.st_birthtimespec.tv_sec) >= began.rounded(.down)
    }

    var description: String {
        queue.sync { seen.isEmpty ? token : seen.keys.sorted().joined(separator: ", ") }
    }

    /// A file that Logic opened under the token and that is gone again is no result: the stem export writes a
    /// Logic-Temp-….tmp beside the stems and removes it (13.0.1, 2027-01-01). It stays in `seen`, so a file that
    /// Logic puts back under its name is still known.
    func closedFiles() -> [String]? {
        queue.sync {
            guard sample(), !seen.isEmpty else { return nil }
            var files: [String] = []
            for (path, id) in seen {
                guard let now = ExportStaging.identity(path).map({ Array($0.prefix(2)) }) else {
                    var info = stat()
                    if lstat(path, &info) != 0, errno == ENOENT { continue }
                    return nil
                }
                files.append(path)
                if now == id { continue }
                guard isLateResult(path) else { return nil }
                seen[path] = now
            }
            return files.isEmpty ? nil : files.sorted()
        }
    }

    func deliver(_ path: String, to target: String, revision: [Int64]) throws {
        guard queue.sync(execute: { sample() && seen[path] == Array(revision.prefix(2)) }) else {
            throw CocoaError(.fileReadUnknown)
        }
        try Self.move(path, to: target, token: token, revision: revision)
    }

    static func move(_ path: String, to target: String, token: String, revision: [Int64]) throws {
        var source = stat(), directory = stat()
        let parent = (target as NSString).deletingLastPathComponent
        guard !token.isEmpty, (path as NSString).pathComponents.contains(where: { $0 == token || $0.hasPrefix(token + ".") }),
              lstat(path, &source) == 0, source.st_nlink == 1, ExportStaging.identity(path) == revision,
              stat(parent, &directory) == 0 else { throw CocoaError(.fileReadUnknown) }
        if source.st_dev == directory.st_dev {
            guard renamex_np(path, target, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        let copy = parent + "/" + token + "." + UUID().uuidString
        let input = open(path, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(input) }
        var opened = stat()
        guard fstat(input, &opened) == 0, opened.st_dev == source.st_dev, opened.st_ino == source.st_ino else {
            throw CocoaError(.fileReadUnknown)
        }
        let output = open(copy, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(output) }
        func stillOurs() -> Bool {
            var held = stat(), named = stat()
            return fstat(output, &held) == 0 && lstat(copy, &named) == 0 &&
                held.st_dev == named.st_dev && held.st_ino == named.st_ino && named.st_nlink == 1
        }
        defer { if stillOurs() { unlink(copy) } }
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0, fsync(output) == 0,
              stillOurs(), FileManager.default.contentsEqual(atPath: path, andPath: copy),
              ExportStaging.identity(path) == revision, stillOurs(),
              renamex_np(copy, target, UInt32(RENAME_EXCL)) == 0,
              ExportStaging.identity(path) == revision, unlink(path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
