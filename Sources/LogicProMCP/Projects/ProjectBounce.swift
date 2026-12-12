import Foundation
import MCP

/// Standalone `project.bounce` with an explicit PCM contract (#1695).
///
/// The caller names the container, bit depth, sample rate, range, destination, overwrite policy and
/// timeout. Logic writes to a unique staged name inside the destination folder; the result is then
/// placed at the final name under the overwrite policy, and every PCM property in the answer is read
/// back from the file's own header (`PCMFileHeader`), never echoed from the request.
enum ProjectBounce {
    enum FileType: String, CaseIterable, Sendable { case wav, aiff, caf
        var fileExtension: String { self == .aiff ? "aif" : rawValue }
    }
    enum BitDepth: String, CaseIterable, Sendable { case b16 = "16", b24 = "24", b32f = "32f" }
    enum Range: String, CaseIterable, Sendable { case project, cycle }
    enum Overwrite: String, CaseIterable, Sendable { case refuse, replace, unique }

    /// The rates Logic's Bounce dialog offers (measured on Logic 13.0).
    static let sampleRates: [Int] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
    static let defaultTimeoutSeconds = 240.0
    /// The command deadline (`DeadlineClass.long`) must outlive the helper plus cleanup.
    static let maximumTimeoutSeconds = 270.0
    /// Time the helper is allowed past its budget to cancel the open dialog (up to 15 s) and report.
    /// Killing it sooner left Logic's Bounce dialog open on the live run of 2026-12-08.
    static let helperCancelGraceSeconds = 25.0
    static let minimumTimeoutSeconds = 5.0

    struct Request: Equatable, Sendable {
        let outputDir: String
        let filename: String
        let fileType: FileType
        let bitDepth: BitDepth
        let sampleRate: Int
        let range: Range
        let overwrite: Overwrite
        let timeoutSeconds: Double

        var finalPath: String { (outputDir as NSString).appendingPathComponent("\(filename).\(fileType.fileExtension)") }
    }

    static let allowedParams: Set<String> = [
        "output_dir", "filename", "file_type", "bit_depth", "sample_rate", "range", "overwrite", "timeout_seconds",
    ]

    struct ParseFailure: Error, Equatable { let message: String }

    static func parse(_ params: [String: Value]) -> Result<Request, ParseFailure> {
        func string(_ key: String) -> String? {
            if case .string(let s)? = params[key] { return s.trimmingCharacters(in: .whitespaces) }
            return nil
        }
        guard let outputDir = string("output_dir"), outputDir.hasPrefix("/") else {
            return .failure(ParseFailure(message: "output_dir must be an absolute folder path"))
        }
        let standardized = (outputDir as NSString).standardizingPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir), isDir.boolValue else {
            return .failure(ParseFailure(message: "output_dir must be an existing folder"))
        }
        guard let filename = string("filename"), !filename.isEmpty, filename.count <= 200,
              !filename.contains("/"), !filename.contains(":"), !filename.hasPrefix("."),
              filename.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else {
            return .failure(ParseFailure(message: "filename must be a plain name without '/', ':', a leading '.', or an extension path"))
        }
        guard let fileType = string("file_type").map({ $0.lowercased() }).flatMap({ $0 == "aif" ? .aiff : FileType(rawValue: $0) }) else {
            return .failure(ParseFailure(message: "file_type must be one of wav, aiff, caf"))
        }
        let depthRaw: String?
        switch params["bit_depth"] {
        case .string(let s)?: depthRaw = s.lowercased()
        case .int(let i)?: depthRaw = String(i)
        default: depthRaw = nil
        }
        guard let bitDepth = depthRaw.flatMap({ BitDepth(rawValue: $0 == "32" ? "32f" : $0) }) else {
            return .failure(ParseFailure(message: "bit_depth must be one of 16, 24, 32f"))
        }
        let rate: Int?
        switch params["sample_rate"] {
        case .int(let i)?: rate = i
        case .double(let d)?: rate = Int(exactly: d)
        default: rate = nil
        }
        guard let sampleRate = rate, sampleRates.contains(sampleRate) else {
            return .failure(ParseFailure(message: "sample_rate must be one of \(sampleRates.map(String.init).joined(separator: ", "))"))
        }
        let range: Range
        if params["range"] == nil { range = .project } else {
            guard let r = string("range").flatMap(Range.init(rawValue:)) else { return .failure(ParseFailure(message: "range must be project or cycle")) }
            range = r
        }
        let overwrite: Overwrite
        if params["overwrite"] == nil { overwrite = .refuse } else {
            guard let o = string("overwrite").flatMap(Overwrite.init(rawValue:)) else {
                return .failure(ParseFailure(message: "overwrite must be refuse, replace or unique"))
            }
            overwrite = o
        }
        var timeout = defaultTimeoutSeconds
        switch params["timeout_seconds"] {
        case nil: break
        case .int(let i)?: timeout = Double(i)
        case .double(let d)?: timeout = d
        default: return .failure(ParseFailure(message: "timeout_seconds must be a number"))
        }
        guard timeout >= minimumTimeoutSeconds, timeout <= maximumTimeoutSeconds else {
            return .failure(ParseFailure(message: "timeout_seconds must be between \(Int(minimumTimeoutSeconds)) and \(Int(maximumTimeoutSeconds))"))
        }
        return .success(Request(outputDir: standardized, filename: filename, fileType: fileType, bitDepth: bitDepth,
                                sampleRate: sampleRate, range: range, overwrite: overwrite, timeoutSeconds: timeout))
    }

    /// The final path under the overwrite policy, decided BEFORE any dialog opens.
    /// `nil` means `refuse` found an existing file.
    static func resolveFinalPath(_ request: Request, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String? {
        let path = request.finalPath
        guard exists(path) else { return path }
        switch request.overwrite {
        case .refuse: return nil
        case .replace: return path
        case .unique:
            let ext = request.fileType.fileExtension
            for n in 2... {
                let candidate = (request.outputDir as NSString).appendingPathComponent("\(request.filename) \(n).\(ext)")
                if !exists(candidate) { return candidate }
            }
            return nil
        }
    }

    // MARK: - Execution

    /// Runs the dialog-driving helper. Production routes `project.bounce` to the Accessibility
    /// channel (`runHelper`), so tests and the parameter census never reach Logic.
    typealias Execute = @Sendable (_ channelParams: [String: String]) async -> ChannelResult

    static let stagedPathKey = "staged_path"

    static func run(
        params: [String: Value],
        execute: Execute,
        stagedSuffix: @Sendable () -> String = { String(UUID().uuidString.prefix(8)).lowercased() },
        sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        now: @Sendable () -> Date = { Date() }
    ) async -> ChannelResult {
        let request: Request
        switch parse(params) {
        case .failure(let failure):
            return .error(HonestContract.encodeStateC(error: .invalidParams, hint: failure.message,
                                                      extras: stateCExtras(stage: "invalid_params", fired: false)))
        case .success(let r): request = r
        }
        guard let finalPath = resolveFinalPath(request) else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "A file already exists at \(request.finalPath) and overwrite is refuse; nothing was opened in Logic.",
                extras: stateCExtras(stage: "artifact_exists", fired: false).merging(["path": request.finalPath]) { $1 }
            ))
        }
        // The staging folder is created by THIS request (mkdir fails if the name exists), so its unique
        // name is the save panel's positive destination identity, and everything cleaned up or published
        // from it is something this request made. Nothing outside it is ever deleted.
        let stagingDir = (request.outputDir as NSString).appendingPathComponent("lpmcp-bounce-\(stagedSuffix())")
        guard mkdir(stagingDir, 0o755) == 0 else {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed, hint: "Could not create a request-owned staging folder in output_dir; nothing was opened in Logic.",
                extras: stateCExtras(stage: "staging_unavailable", fired: false).merging(["path": stagingDir]) { $1 }))
        }
        let stagedPath = (stagingDir as NSString).appendingPathComponent("bounce.\(request.fileType.fileExtension)")
        let started = now()
        let deadline = started.addingTimeInterval(request.timeoutSeconds)
        let answer = await execute([
            stagedPathKey: stagedPath,
            "file_type": request.fileType.rawValue,
            "bit_depth": request.bitDepth.rawValue,
            "sample_rate": String(request.sampleRate),
            "range": request.range.rawValue,
            "timeout_seconds": String(request.timeoutSeconds),
        ])
        let helperJSON = answer.message.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let timedOut = helperJSON?["error"] as? String == "bounce_timed_out" || helperJSON?["error"] as? String == "bounce_helper_timed_out"
        let fired = (helperJSON?["bounce_fired"] as? Bool) ?? timedOut
        let helperError = helperJSON?["error"] as? String
        func timeoutAnswer() -> ChannelResult {
            let cleanup = removeStaging(stagingDir, staged: stagedPath)
            // Only what was observed: the helper's own cancel result (absent when it was killed) and the
            // folder's state after our cleanup.
            let cancelled = helperJSON?["dialog_cancelled"] as? Bool
            let dialog = cancelled == true ? "The Bounce dialog was cancelled." :
                cancelled == false ? "Cancelling the Bounce dialog was not confirmed; Logic may still show it." :
                "Whether the Bounce dialog was cancelled was not observed."
            let files = cleanup.leftBehind ? " The staging folder \(stagingDir) could not be removed." : " No file from this request was left behind."
            return .error(HonestContract.encodeStateC(
                error: .operationTimeout,
                hint: "The bounce did not finish within timeout_seconds=\(request.timeoutSeconds). " + dialog + files,
                extras: stateCExtras(stage: "bounce_timed_out", fired: fired).merging([
                    "timeout_seconds": request.timeoutSeconds, "stray_file_removed": cleanup.removedFile,
                    "staging_left_behind": cleanup.leftBehind, "dialog_cancelled": cancelled as Any,
                    "helper": helperJSON as Any,
                ]) { $1 }
            ))
        }
        if timedOut || now() > deadline { return timeoutAnswer() }
        guard answer.isSuccess, let json = helperJSON, (json["success"] as? Bool) == true else {
            let cleanup = removeStaging(stagingDir, staged: stagedPath)
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "Logic did not produce the bounce: \(helperError ?? "helper returned no result")",
                extras: stateCExtras(stage: helperError ?? "bounce_helper_failed", fired: fired).merging([
                    "stray_file_removed": cleanup.removedFile, "staging_left_behind": cleanup.leftBehind, "helper": helperJSON as Any,
                ]) { $1 }
            ))
        }
        // Completion: the staged file exists, its size is stable, and its header is valid and complete,
        // all within the one deadline; nothing is published after it.
        guard await waitForStableSize(stagedPath, deadline: deadline, now: now, sleep: sleep) else { return timeoutAnswer() }
        let header: PCMFileHeader
        switch PCMFileHeader.read(path: stagedPath) {
        case .failure(let error):
            let cleanup = removeStaging(stagingDir, staged: stagedPath)
            return .error(HonestContract.encodeStateC(error: .axWriteFailed, hint: "The bounced file's header is not valid PCM: \(error)",
                                                      extras: stateCExtras(stage: "header_invalid", fired: true)
                                                          .merging(["stray_file_removed": cleanup.removedFile]) { $1 }))
        case .success(let h): header = h
        }
        let readIdentity = fileIdentity(stagedPath)
        if now() > deadline { return timeoutAnswer() }
        let replacing = request.overwrite == .replace && FileManager.default.fileExists(atPath: finalPath)
        // Publish only the file whose header was read: a replacement in between is refused.
        let placeError = readIdentity != nil && fileIdentity(stagedPath) == readIdentity
            ? place(staged: stagedPath, final: finalPath, overwrite: request.overwrite)
            : "the staged file changed between its header read and placement; nothing was published"
        if let placeError {
            let cleanup = removeStaging(stagingDir, staged: stagedPath)
            return .error(HonestContract.encodeStateC(error: .axWriteFailed, hint: placeError,
                                                      extras: stateCExtras(stage: "artifact_place_failed", fired: true)
                                                          .merging(["path": finalPath, "stray_file_removed": cleanup.removedFile]) { $1 }))
        }
        _ = removeStaging(stagingDir, staged: stagedPath)
        let size = (try? FileManager.default.attributesOfItem(atPath: finalPath)[.size] as? NSNumber)?.int64Value ?? 0
        let matches = header.fileType == request.fileType.rawValue && header.bitDepth == request.bitDepth.rawValue
            && header.sampleRate == Double(request.sampleRate)
        let extras: [String: Any] = [
            "operation": "project.bounce",
            "path": finalPath,
            "size_bytes": size,
            "file_type": header.fileType,
            "bit_depth": header.bitDepth,
            "sample_rate": header.sampleRate,
            "channel_count": header.channelCount,
            "frame_count": header.frameCount,
            "duration_seconds": header.durationSeconds,
            "source": "file_header",
            "requested": [
                "file_type": request.fileType.rawValue, "bit_depth": request.bitDepth.rawValue,
                "sample_rate": request.sampleRate, "range": request.range.rawValue,
                "overwrite": request.overwrite.rawValue, "filename": request.filename,
            ],
            "matches_request": matches,
            "replaced_existing": replacing,
            "elapsed_seconds": (now().timeIntervalSince(started) * 10).rounded() / 10,
        ]
        if matches { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
    }

    /// The Accessibility channel's half: run `logic_bounce.py` for the staged path, bounded by the
    /// caller's timeout plus a grace for the helper to cancel and report.
    static func runHelper(
        _ params: [String: String],
        helperPath: String? = ProjectExportExecutor.resolveBounceHelperPath(),
        runProcess: @Sendable (String, [String], TimeInterval) -> BoundedProcessRunner.Result = { exe, args, timeout in
            BoundedProcessRunner.run(executable: exe, arguments: args, timeout: timeout)
        }
    ) -> ChannelResult {
        guard let staged = params[stagedPathKey], let timeout = params["timeout_seconds"].flatMap(Double.init) else {
            return .error(#"{"success":false,"error":"bounce_params_missing","bounce_fired":false}"#)
        }
        guard let helperPath else {
            return .error(#"{"success":false,"error":"bounce_helper_missing","bounce_fired":false}"#)
        }
        let args = [
            helperPath, "--target-path", staged, "--exact-destination",
            "--file-type", params["file_type"] ?? "", "--bit-depth", params["bit_depth"] ?? "",
            "--sample-rate", params["sample_rate"] ?? "", "--range", params["range"] ?? "",
            "--budget-seconds", String(max(timeout - 3, 2)),
        ]
        switch runProcess(ProjectExportExecutor.resolvePython3Path(), args, timeout + helperCancelGraceSeconds) {
        case .timedOut:
            return .error(#"{"success":false,"error":"bounce_helper_timed_out","bounce_fired":true}"#)
        case .spawnFailed(let message):
            return .error(HonestContract.jsonString(["success": false, "error": "bounce_helper_spawn_failed: \(message)", "bounce_fired": false]))
        case .completed(let output):
            let text = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return output.exitCode == 0 ? .success(text) : .error(text.isEmpty ? HonestContract.jsonString(
                ["success": false, "error": "bounce_helper_exit_\(output.exitCode)", "bounce_fired": false]) : text)
        }
    }

    static func stateCExtras(stage: String, fired: Bool) -> [String: Any] {
        ["operation": "project.bounce", "failure_stage": stage, "verified": false, "bounce_fired": fired,
         "write_attempted": fired, "safe_to_retry": !fired]
    }

    /// Removes the request-owned staged file and the staging folder. `rmdir` refuses a folder that
    /// holds anything else, so nothing this request did not create is deleted.
    static func removeStaging(_ dir: String, staged: String) -> (removedFile: Bool, leftBehind: Bool) {
        var info = stat()
        let removed = lstat(staged, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && unlink(staged) == 0
        _ = rmdir(dir)
        return (removed, FileManager.default.fileExists(atPath: dir))
    }

    static func fileIdentity(_ path: String) -> [UInt64]? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return [UInt64(info.st_dev), UInt64(info.st_ino), UInt64(info.st_size)]
    }

    static func waitForStableSize(_ path: String, deadline: Date, now: @Sendable () -> Date = { Date() },
                                  sleep: @Sendable (TimeInterval) async -> Void) async -> Bool {
        var last: Int64 = -1
        while now() < deadline {
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? -1
            if size > 0 && size == last { return true }
            last = size
            await sleep(0.5)
        }
        return false
    }

    /// Moves the staged file to its final name. `replace` swaps atomically (rename(2)); `refuse` and
    /// `unique` use link(2), which fails rather than overwrite a file that appeared meanwhile.
    static func place(staged: String, final: String, overwrite: Overwrite) -> String? {
        if overwrite == .replace {
            return rename(staged, final) == 0 ? nil : "rename failed: \(String(cString: strerror(errno)))"
        }
        guard link(staged, final) == 0 else {
            return errno == EEXIST ? "a file appeared at \(final) during the bounce; nothing was overwritten"
                : "link failed: \(String(cString: strerror(errno)))"
        }
        unlink(staged)
        return nil
    }
}
