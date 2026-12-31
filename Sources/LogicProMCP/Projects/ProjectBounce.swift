import Foundation
import MCP

/// Standalone `project.bounce` with an explicit PCM contract (#1695).
///
/// The caller names the container, bit depth, sample rate, range, destination, overwrite policy and
/// timeout. Logic writes under a UUID in its remembered folder. The finished file passes through staging and
/// then gets the final name under the overwrite policy, and every PCM property in the answer
/// is read back from the file's own header (`PCMFileHeader`), never echoed from the request.
/// `project.export_run` and `project.export_resume` make their bounces here too.
enum ProjectBounce {
    enum FileType: String, CaseIterable, Codable, Sendable { case wav, aiff, caf
        var fileExtension: String { self == .aiff ? "aif" : rawValue }
    }
    enum BitDepth: String, CaseIterable, Codable, Sendable { case b16 = "16", b24 = "24", b32f = "32f" }
    enum Range: String, Codable, Sendable { case project, cycle
        /// Cycle off and the range the window then shows, that of a selection. Callers cannot name it.
        case selection
    }
    enum Overwrite: String, CaseIterable, Codable, Sendable { case refuse, replace, unique }

    /// The rates Logic's Bounce dialog offers (measured on Logic 13.0).
    static let sampleRates: [Int] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
    static let defaultTimeoutSeconds = 240.0
    /// The command deadline (`DeadlineClass.long`) must outlive it.
    static let maximumTimeoutSeconds = 270.0
    static let minimumTimeoutSeconds = 5.0

    /// A nil setting is one the caller did not name: it stays as Logic has it and is in the answer.
    struct Request: Codable, Equatable, Sendable {
        var projectPath = ""
        let outputDir: String
        let filename: String
        let fileType: FileType
        let bitDepth: BitDepth?
        let sampleRate: Int?
        var range: Range?
        let overwrite: Overwrite
        let timeoutSeconds: Double

        var finalPath: String { (outputDir as NSString).appendingPathComponent("\(filename).\(fileType.fileExtension)") }
        var asked: [String: String] {
            var asked = ["file_type": fileType.rawValue]
            asked["bit_depth"] = bitDepth?.rawValue
            asked["sample_rate"] = sampleRate.map(String.init)
            asked["range"] = range?.rawValue
            return asked
        }
    }

    static let allowedParams: Set<String> = [
        "path", "project_ref",
        "output_dir", "filename", "file_type", "bit_depth", "sample_rate", "range", "overwrite", "timeout_seconds",
    ]

    struct ParseFailure: Error, Equatable { let message: String }

    /// The settings a caller may name; nil is not named.
    struct Settings: Codable, Equatable, Sendable {
        var bitDepth: BitDepth?
        var sampleRate: Int?
        var range: Range?

        enum CodingKeys: String, CodingKey { case bitDepth = "bit_depth", sampleRate = "sample_rate", range }
    }
    private static let bitDepthHint = "bit_depth must be one of 16, 24, 32f"
    private static let sampleRateHint = "sample_rate must be one of \(sampleRates.map(String.init).joined(separator: ", "))"

    static func parseSettings(_ params: [String: Value]) -> Result<Settings, ParseFailure> {
        var settings = Settings()
        if let given = params["bit_depth"] {
            let raw = given.intValue.map(String.init) ?? given.stringValue?.lowercased() ?? ""
            settings.bitDepth = BitDepth(rawValue: raw == "32" ? "32f" : raw)
            guard settings.bitDepth != nil else { return .failure(ParseFailure(message: bitDepthHint)) }
        }
        if let given = params["sample_rate"] {
            settings.sampleRate = given.intValue ?? given.doubleValue.flatMap { Int(exactly: $0) }
            guard let rate = settings.sampleRate, sampleRates.contains(rate) else { return .failure(ParseFailure(message: sampleRateHint)) }
        }
        if let given = params["range"] {
            settings.range = given.stringValue.flatMap(Range.init(rawValue:))
            guard settings.range == .project || settings.range == .cycle else { return .failure(ParseFailure(message: "range must be project or cycle")) }
        }
        return .success(settings)
    }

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
        let settings: Settings
        switch parseSettings(params) {
        case .failure(let failure): return .failure(failure)
        case .success(let parsed): settings = parsed
        }
        guard let bitDepth = settings.bitDepth else { return .failure(ParseFailure(message: bitDepthHint)) }
        guard let sampleRate = settings.sampleRate else { return .failure(ParseFailure(message: sampleRateHint)) }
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
                                sampleRate: sampleRate, range: settings.range ?? .project, overwrite: overwrite, timeoutSeconds: timeout))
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

    /// The routed operation carries the whole request under this key.
    static let requestKey = "request"

    /// Validates, then sends the request once. A refusal here has not touched Logic.
    static func run(params: [String: Value], project: String, range: Range? = nil, execute: ([String: String]) async -> ChannelResult) async -> ChannelResult {
        var request: Request
        switch parse(params) {
        case .failure(let failure):
            return .error(HonestContract.encodeStateC(error: .invalidParams, hint: failure.message, extras: [
                "operation": "project.bounce", "failure_stage": "invalid_params", "verified": false,
                "bounce_fired": false, "write_attempted": false, "safe_to_retry": true,
            ]))
        case .success(let parsed): request = parsed
        }
        request.projectPath = project
        if let range { request.range = range }
        guard resolveFinalPath(request) != nil, let json = try? JSONEncoder().encode(request) else {
            return envelope(existing(request), request)
        }
        return await execute([requestKey: String(decoding: json, as: UTF8.self)])
    }

    private static func existing(_ request: Request) -> Outcome {
        Outcome(state: .refused, stage: "artifact_exists",
                hint: "A file already exists at \(request.finalPath) and overwrite is refuse; nothing was opened in Logic.",
                path: request.finalPath)
    }

    struct Outcome: Sendable {
        enum State: String, Sendable { case verified = "A", uncertain = "B", refused = "C" }
        var state: State
        /// Why this is not State A.
        var stage: String?
        var hint: String?
        /// Whether this call pressed Bounce.
        var fired = false
        /// Whether the file is from an earlier call that never got its answer.
        var recovered = false
        var path: String
        var header: PCMFileHeader?
        var settings: BounceSettings?
        /// What an export left behind whose result has no name yet.
        var unfinished: String?
        var cycle: ExportRun.Cycle?
        var metronome: Bool?
        var cycleRestored: Bool? { cycle?.restored }
    }

    /// One bounce, sent at most once. An earlier one for the same project and target is looked at first.
    static func perform(_ request: Request, logic: ExportRun.Logic) -> Outcome {
        guard !request.projectPath.isEmpty else {
            return Outcome(state: .refused, stage: "no_project_named", hint: "Name the project with path or project_ref: this session has "
                + "not opened or read one. Nothing was bounced.", path: request.finalPath)
        }
        guard let target = resolveFinalPath(request) else { return existing(request) }
        let staging = ExportStaging.bounce(project: request.projectPath, target: target), file = staging.file ?? ""
        var metronome: Bool?
        func said(_ hint: String, _ cycle: ExportRun.Cycle?) -> String { [hint, cycle?.note].compactMap { $0 }.joined(separator: " ") }
        func uncertain(_ problem: ExportRun.Problem, fired: Bool, cycle: ExportRun.Cycle?) -> Outcome {
            Outcome(state: .uncertain, stage: problem.stage, hint: said(problem.hint, cycle), fired: fired, path: target,
                    settings: staging.readIntent()?.settings, unfinished: staging.leftovers, cycle: cycle, metronome: metronome)
        }
        let end = ExportRun(
            logic: logic, staging: staging, project: request.projectPath, target: target, asked: request.asked,
            range: request.range, timeout: request.timeoutSeconds,
            press: { marker, beforePress in
                metronome = logic.metronome()
                try logic.bounce(request, file, marker, beforePress)
            },
            incomplete: { intent, files in incomplete(intent, file: files.first ?? file, pause: logic.pause) }
        ).run()
        switch end {
        case .refused(let problem, let cycle):
            return Outcome(state: .refused, stage: problem.stage, hint: said(problem.hint + " Nothing was bounced.", cycle),
                           path: target, cycle: cycle, metronome: metronome)
        case .uncertain(let problem, let fired, let cycle):
            return uncertain(problem, fired: fired, cycle: cycle)
        case .finished(let intent, _, let fired, let cycle):
            guard case .success(let header) = PCMFileHeader.read(path: file) else {
                return uncertain(.init(stage: "header_unreadable", hint: "The bounced file's header could not be read."), fired: fired, cycle: cycle)
            }
            if let delivered = intent.delivered, delivered[file] != ExportStaging.identity(file) {
                return uncertain(.init(stage: "staging_changed", hint: "The staged audio changed before publication."), fired: fired, cycle: cycle)
            }
            if let reason = ExportStaging.rename(file, to: target, replace: request.overwrite == .replace) {
                return uncertain(.init(stage: "artifact_place_failed", hint: "The bounce is finished at \(file), but \(reason)."), fired: fired, cycle: cycle)
            }
            staging.close()
            var outcome = Outcome(state: .verified, fired: fired, recovered: !fired, path: target, header: header,
                                  settings: intent.settings, cycle: cycle, metronome: metronome)
            if let mismatch = intent.settings?.mismatch(header) {
                (outcome.state, outcome.stage, outcome.hint) = (.uncertain, "file_differs_from_settings", "The file has \(mismatch).")
            }
            return outcome
        }
    }

    /// Complete means: no longer growing, a whole header, and not shorter than the
    /// range. It can be longer, by the audio tail.
    private static func incomplete(
        _ intent: ExportStaging.Intent, file: String, pause: (TimeInterval) -> Void
    ) -> String? {
        if let reason = ExportStaging.unfinished(file, pause: pause) { return reason }
        guard case .success(let header) = PCMFileHeader.read(path: file), let seconds = intent.settings?.seconds else {
            return "its length could not be compared"
        }
        guard header.durationSeconds >= Double(seconds) - 0.5 else {
            return "it is \(header.durationSeconds) s long and the range was \(seconds) s"
        }
        return nil
    }

    /// The answer of `project.bounce`.
    static func envelope(_ outcome: Outcome, _ request: Request) -> ChannelResult {
        var extras: [String: Any] = [
            "operation": "project.bounce", "project_path": request.projectPath, "path": outcome.path,
            "bounce_fired": outcome.fired, "write_attempted": outcome.fired, "recovered": outcome.recovered,
            "requested": request.asked.merging(["overwrite": request.overwrite.rawValue, "filename": request.filename]) { $1 },
        ]
        if outcome.fired || outcome.metronome != nil {
            extras["metronome"] = outcome.metronome.map { $0 ? "on" : "off" } ?? "unreadable"
        }
        if outcome.metronome == true {
            extras["advice"] = "Turn off the metronome before bouncing if you want a file without the click."
        }
        extras["settings"] = outcome.settings?.json
        extras["unfinished"] = outcome.unfinished
        extras["cycle_restored"] = outcome.cycleRestored
        if let cycle = outcome.cycle, !cycle.restored { extras["cycle_before"] = cycle.before ? "on" : "off" }
        extras["failure_stage"] = outcome.stage
        if let header = outcome.header {
            extras.merge([
                "file_type": header.fileType, "bit_depth": header.bitDepth, "sample_rate": header.sampleRate,
                "channel_count": header.channelCount, "frame_count": header.frameCount,
                "duration_seconds": header.durationSeconds, "source": "file_header",
                "size_bytes": ExportStaging.identity(outcome.path)?[2] ?? 0, "matches_request": outcome.state == .verified,
            ]) { $1 }
        }
        switch outcome.state {
        case .verified:
            return .success(HonestContract.encodeStateA(extras: extras))
        case .uncertain:
            extras["hint"] = outcome.hint
            extras["safe_to_retry"] = false
            return .success(HonestContract.encodeStateB(
                reason: outcome.header == nil ? .readbackUnavailable : .readbackMismatch, extras: extras))
        case .refused:
            // A pre-press refusal can leave a panel or Cycle change behind.
            extras["safe_to_retry"] = outcome.stage == "artifact_exists" || outcome.stage == "no_project_named"
            extras["verified"] = false
            return .error(HonestContract.encodeStateC(
                error: outcome.stage == "artifact_exists" ? .invalidParams : .unsupportedState, hint: outcome.hint ?? "", extras: extras))
        }
    }
}
