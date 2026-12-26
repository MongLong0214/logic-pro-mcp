import CryptoKit
import Foundation
import MCP

/// #1906 phase 3: which Logic a closed project was saved by, and whether the installed Logic is
/// one whose re-save these offline edits were measured against.
///
/// File format 2513 is what Logic 12.x writes (logicxkit's 12.3.1 corpus) and 2514 what Logic 13.0
/// writes. The editor supports the current Logic only: a 12.3.1 project is named as such and must
/// be opened and saved in Logic 13 first. A file format newer than any measured is refused, never
/// guessed at, because its record layout has not been read.
enum OfflineVersionGate {
    static let logicVersionByFormat: [Int: String] = [2513: "12.3.1", 2514: "13.0"]
    /// The Logic major whose saves the edits were measured on.
    static let measuredMajor = 13

    struct Verdict: Equatable {
        let fileFormat: Int
        let installedLogicVersion: String?
        /// Nil when the editor was not asked to check the installed Logic (a test double).
        let installedChecked: Bool
        let reason: String?
        var allowed: Bool { reason == nil }
        var fileLogicVersion: String? { OfflineVersionGate.logicVersionByFormat[fileFormat] }

        var json: [String: Any] {
            var out: [String: Any] = [
                "file_format": fileFormat, "file_logic_version": fileLogicVersion as Any? ?? NSNull(),
                "measured_logic_major": OfflineVersionGate.measuredMajor, "allowed": allowed,
            ]
            if installedChecked { out["installed_logic_version"] = installedLogicVersion as Any? ?? NSNull() }
            if let reason { out["reason"] = reason }
            return out
        }
    }

    /// `CFBundleShortVersionString` of the Logic bundle at `appPath`, read from its Info.plist
    /// without launching it. Nil when no Logic is installed there.
    static func installedLogicVersion(appPath: String = LogicProTarget.preferredInstalledApplicationPath()) -> String? {
        let plist = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist) else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }

    static func major(_ version: String) -> Int? {
        version.split(separator: ".").first.flatMap { Int($0) }
    }

    /// `installed` is the installed Logic's version; pass `checkInstalled: false` only when no
    /// Logic is involved (a read).
    static func check(fileFormat: Int, installed: String?, checkInstalled: Bool) -> Verdict {
        func verdict(_ reason: String?) -> Verdict {
            Verdict(fileFormat: fileFormat, installedLogicVersion: installed, installedChecked: checkInstalled, reason: reason)
        }
        if checkInstalled {
            guard let installed else {
                return verdict("no Logic Pro is installed where the editor looks; an offline edit is proven only by Logic re-opening and saving it")
            }
            guard major(installed) == measuredMajor else {
                return verdict("the installed Logic Pro is \(installed); offline edits are measured on Logic \(measuredMajor) only")
            }
        }
        if LogicProjectData.supportedFileFormats.contains(fileFormat) { return verdict(nil) }
        if let saved = logicVersionByFormat[fileFormat] {
            return verdict("the project was last saved by Logic \(saved) (file format \(fileFormat)); open and save it in Logic \(measuredMajor) first")
        }
        if let newest = logicVersionByFormat.keys.max(), fileFormat > newest {
            return verdict("file format \(fileFormat) is newer than any measured (Logic \(logicVersionByFormat[newest] ?? "?") writes \(newest)); its layout has not been read, so nothing is edited")
        }
        return verdict("file format \(fileFormat) is not one any measured Logic writes")
    }
}

extension OfflineProjectEditor {
    // MARK: - Version gate around every offline write

    /// The editor's run, behind the version gate: the source's file format must be the current
    /// Logic's and, when the session can say, the installed Logic must be the measured major.
    static func runGated(_ request: Request, session: Session, now: @Sendable () -> Date = Date.init) async -> Outcome {
        if let data = try? load(URL(fileURLWithPath: request.source)) {
            let checked = session.logicVersion != nil
            let verdict = OfflineVersionGate.check(fileFormat: data.fileFormat, installed: session.logicVersion?(),
                                                   checkInstalled: checked)
            guard verdict.allowed else {
                return Outcome(success: false, json: [
                    "success": false, "verified": false, "state": "C", "error": "unsupported_state",
                    "hint": verdict.reason ?? "", "version_gate": verdict.json, "write_attempted": false,
                ])
            }
        }
        // A missing or unreadable source is refused by `run` with its own error.
        let outcome = await run(request, session: session, now: now)
        guard let plan = request.organize else { return outcome }
        guard let path = outcome.json["path"] as? String, outcome.json["write_attempted"] as? Bool != false else {
            var json = outcome.json
            json["organize"] = OfflineOrganize.notRun(plan)
            return Outcome(success: outcome.success, json: json)
        }
        let read = OfflineOrganize.readback(plan, path: path, verified: outcome.success)
        var json = outcome.json
        json["organize"] = read.json
        if outcome.success, !read.matches {
            json.merge(["success": false, "verified": false, "state": "C", "error": "readback_mismatch",
                        "hint": "the track list Logic saved is not the planned one"]) { _, b in b }
            return Outcome(success: false, json: json)
        }
        return Outcome(success: outcome.success, json: json)
    }

    /// `offline_read`'s answer with the file's Logic version beside it (no Logic involved).
    static func readWithVersion(path: String) -> Outcome {
        let base = read(path: path)
        guard base.success, let format = base.json["file_format"] as? Int else { return base }
        var json = base.json
        json["version_gate"] = OfflineVersionGate.check(fileFormat: format, installed: nil, checkInstalled: false).json
        return Outcome(success: true, json: json)
    }

    // MARK: - Project modes of offline_edit

    /// `offline_edit`'s `mode`. `edit` (the default) applies `edits`; the others need no edit list.
    enum ProjectMode: String, CaseIterable {
        case edit
        /// A closed project copied to a new path, proven by Logic opening and saving the copy.
        case saveAs = "save_as"
        /// A new project made from a template Logic saved, proven the same way.
        case new
        /// A retained `plan_session_repair` plan applied to a closed project's copy.
        case sessionRepair = "session_repair"
        /// The plan `organize_plan { path }` showed, applied to a closed project's copy.
        case organize
    }

    /// Where Logic keeps the user's own project templates.
    static let defaultTemplateFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Music/Audio Music Apps/Project Templates")

    static func projectMode(_ params: [String: Value]) throws -> ProjectMode {
        guard let raw = params["mode"] else { return .edit }
        guard case .string(let s) = raw, let mode = ProjectMode(rawValue: s) else {
            throw LogicProjectData.Failure.outOfRange("mode must be one of: \(ProjectMode.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return mode
    }

    /// A template given by absolute path, or by name from the user's Project Templates folder.
    static func resolveTemplate(_ template: String, folder: URL = defaultTemplateFolder) throws -> String {
        func fail(_ s: String) -> LogicProjectData.Failure { .outOfRange(s) }
        if template.hasPrefix("/") {
            guard template.hasSuffix(".logicx") else { throw fail("template must be an absolute .logicx path or a template name") }
            return template
        }
        let name = template.hasSuffix(".logicx") ? String(template.dropLast(7)) : template
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw fail("template name \(template) is not a single file name")
        }
        return folder.appendingPathComponent(name + ".logicx").path
    }

    /// The request for a non-edit mode. Each needs a new `destination`: a copy is never written
    /// over the caller's project, and none of these modes accepts `owned` or `edits`.
    static func parseProjectMode(_ mode: ProjectMode, params: [String: Value],
                                 templateFolder: URL = defaultTemplateFolder) throws -> Request {
        func fail(_ s: String) -> LogicProjectData.Failure { .outOfRange(s) }
        func string(_ k: String) -> String? { if case .string(let s)? = params[k], !s.isEmpty { return s }; return nil }
        guard params["edits"] == nil, params["owned"] == nil else {
            throw fail("mode \(mode.rawValue) takes no edits and no owned; it always writes a new destination")
        }
        guard params["organize_plan"] == nil || mode == .organize || mode == .sessionRepair else {
            throw fail("organize_plan goes with mode organize or session_repair")
        }
        guard let destination = string("destination") else { throw fail("mode \(mode.rawValue) needs destination: a new absolute .logicx path") }
        switch mode {
        case .edit:
            throw fail("mode edit is parsed by the edit list")
        case .saveAs:
            guard params["repair_plan"] == nil else { throw fail("save_as takes source and destination only") }
            guard let source = string("source") else { throw fail("save_as needs source: the closed project to copy") }
            return Request(source: source, destination: destination, owned: false, operations: [])
        case .new:
            guard params["repair_plan"] == nil else { throw fail("new takes source (the template) and destination only") }
            guard let template = string("source") else { throw fail("new needs source: the template, an absolute .logicx Logic saved or a template name") }
            return Request(source: try resolveTemplate(template, folder: templateFolder), destination: destination,
                           owned: false, operations: [])
        case .sessionRepair:
            guard let source = string("source") else { throw fail("session_repair needs source: the closed project the plan was made for") }
            guard case .object(let plan)? = params["repair_plan"] else {
                throw fail("session_repair needs repair_plan: the plan object plan_session_repair returned")
            }
            var edits = try OfflineSessionRepair.edits(plan: plan)
            // A missing or unreadable source is refused by `run` with its own error.
            if let data = try? load(URL(fileURLWithPath: source)) { edits = try OfflineSessionRepair.addressed(edits, in: data) }
            let repair = try parse(["source": source, "destination": destination, "edits": edits])
            guard let organize = params["organize_plan"] else { return repair }
            return try OfflineOrganize.request(source: source, destination: destination, applying: organize, after: repair.operations)
        case .organize:
            guard params["repair_plan"] == nil else { throw fail("organize takes organize_plan; mode session_repair takes both plans") }
            guard let source = string("source") else { throw fail("organize needs source: the closed project the plan was made for") }
            return try OfflineOrganize.request(source: source, destination: destination, applying: params["organize_plan"])
        }
    }
}

/// #1906 phase 3: a `plan_session_repair` plan applied to the closed project file.
///
/// The plan is checked against its own digest, so it is applied exactly as planned. Each step
/// becomes one offline edit on the mixer channel the plan itself names (the strip name it read
/// for that track); a step the file editor cannot express refuses the whole plan, so a repair is
/// never applied in part. Whether the edits hold is then proven by the editor's two Logic round
/// trips like any other offline edit.
enum OfflineSessionRepair {
    /// Plan reasons that only say a live (click) adapter is missing; they do not apply offline.
    static func isLiveOnlyReason(_ reason: String) -> Bool {
        reason.hasSuffix("_adapter_unavailable") || [
            "naming_operation_unregistered", "input_goal_verification_unavailable",
            "retained_goal_verification_unavailable",
        ].contains(reason)
    }

    static func failure(_ s: String) -> LogicProjectData.Failure { .outOfRange("repair_plan: " + s) }

    /// The digest the planner wrote: SHA-256 of the plan without `digest` and `plan_id`, encoded
    /// the way the planner encodes it (sorted keys, compact).
    static func digest(of plan: [String: Value]) throws -> String {
        var body = plan
        body.removeValue(forKey: "digest")
        body.removeValue(forKey: "plan_id")
        let canonical = try encodeJSONStrict(Value.object(body), compact: true)
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Track reference to the strip name the plan observed for it (`associated_strip_names`).
    static func channelLabels(_ steps: [Value]) -> [String: String] {
        var out: [String: String] = [:]
        var ambiguous: Set<String> = []
        for step in steps {
            guard let s = step.objectValue, let ref = s["target_ref"]?.stringValue,
                  let names = s["associated_strip_names"]?.arrayValue, names.count == 1,
                  let name = names[0].objectValue?["observed_name"]?.stringValue, !name.isEmpty else { continue }
            if let have = out[ref], have != name { ambiguous.insert(ref) }
            out[ref] = name
        }
        for ref in ambiguous { out.removeValue(forKey: ref) }
        return out
    }

    static let byTrackName = "by_track_name"

    /// The plan names a strip as the live Mixer shows it, which is its track's name; the file's edits
    /// take the channel label (`Audio 3`). A strip without a name of its own shows its label.
    static func addressed(_ edits: [[String: Any]], in data: LogicProjectData) throws -> [[String: Any]] {
        let objects = Dictionary(data.trackObjects().map { ($0.uuid, $0.name) }, uniquingKeysWith: { a, _ in a })
        let channels = data.routedChannels().filter(\.inUse)
        return try edits.map { edit in
            guard let shown = edit["channel"] as? String else { return edit }
            let named = channels.filter { objects[$0.own].flatMap { $0 } == shown }
            guard named.count < 2 else { throw failure("\(named.count) strips are named \(shown); give each its own name in Logic and make a new plan") }
            var out = edit
            if out.removeValue(forKey: byTrackName) != nil, named.isEmpty { throw failure("the file has no track named \(shown); make a new plan") }
            if let label = named.first?.label { out["channel"] = label }
            return out
        }
    }

    static func edits(plan: [String: Value]) throws -> [[String: Any]] {
        guard plan["schema"]?.stringValue == ProjectSessionAudit.sessionRepairPlanSchema else {
            throw failure("schema must be \(ProjectSessionAudit.sessionRepairPlanSchema)")
        }
        guard let digest = plan["digest"]?.stringValue, digest.utf8.count == 64 else { throw failure("digest is missing") }
        guard (try? Self.digest(of: plan)) == digest else {
            throw failure("the plan does not match its digest; apply the plan exactly as plan_session_repair returned it")
        }
        if let questions = plan["questions"]?.arrayValue, !questions.isEmpty {
            throw failure("the plan has \(questions.count) open question(s); answer them in a new plan first")
        }
        guard let steps = plan["steps"]?.arrayValue else { throw failure("steps are missing") }
        let labels = channelLabels(steps)
        var edits: [[String: Any]] = []
        var refused: [String] = []
        for value in steps {
            guard let step = value.objectValue, let kind = step["kind"]?.stringValue else {
                refused.append("a step without a kind"); continue
            }
            let id = step["id"]?.stringValue ?? kind
            let blocked = (step["blocked_reasons"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !isLiveOnlyReason($0) }
            guard blocked.isEmpty else { refused.append("\(id): blocked (\(blocked.joined(separator: ", ")))"); continue }
            func channel() -> String? { step["target_ref"]?.stringValue.flatMap { labels[$0] } }
            let after = step["after"]?.objectValue ?? [:]
            switch kind {
            case "name":
                guard let name = after["name"]?.stringValue, !name.isEmpty else { refused.append("\(id): no new name"); continue }
                if let ch = channel() {
                    edits.append(["field": "track_name", "channel": ch, "value": name])
                } else if let track = step["before"]?.objectValue?["name"]?.stringValue, !track.isEmpty {
                    // No strip was associated: the track's own name finds it, when only one track has it.
                    edits.append(["field": "track_name", "channel": track, "value": name, Self.byTrackName: true])
                } else { refused.append("\(id): neither the track's name nor its strip was observed") }
            case "input_assignment":
                guard let ch = channel() else { refused.append("\(id): no strip name observed for the track"); continue }
                guard after["kind"]?.stringValue == "bus", let bus = after["number"]?.intValue else {
                    refused.append("\(id): only a bus input is written offline"); continue
                }
                edits.append(["field": "input", "channel": ch, "value": "Bus \(bus)"])
            case "send_assignment":
                guard let ch = channel() else { refused.append("\(id): no strip name observed for the track"); continue }
                guard let slot = step["physical_slot"]?.intValue else {
                    refused.append("\(id): the send has no physical slot"); continue
                }
                if after["remove"]?.boolValue == true {
                    edits.append(["field": "send_remove", "channel": ch, "slot": slot])
                } else if let bus = after["bus"]?.intValue {
                    // An empty slot before the repair gets a new send; an occupied one is re-pointed.
                    if step["before"] == nil || step["before"] == .null {
                        edits.append(["field": "send_add", "channel": ch, "value": bus])
                    } else {
                        edits.append(["field": "send_destination", "channel": ch, "slot": slot, "value": bus])
                    }
                } else {
                    refused.append("\(id): only a bus send or a send removal is written offline")
                }
            case "main_output":
                guard let ch = channel() else { refused.append("\(id): the step names no track the plan observed a strip for"); continue }
                if after["output"]?.stringValue == "bus", let bus = after["bus_number"]?.intValue {
                    edits.append(["field": "output", "channel": ch, "value": "Bus \(bus)"])
                } else if after["kind"]?.stringValue == "physical", let ports = after["ports"]?.arrayValue?.compactMap(\.intValue),
                          ports.count == 2 {
                    edits.append(["field": "output", "channel": ch, "value": "Output \(ports[0])-\(ports[1])"])
                } else {
                    refused.append("\(id): only a bus or a physical output pair is written offline")
                }
            case "mixer_visibility":
                refused.append("\(id): Mixer visibility is window state of an open project; drop it from the policy for an offline repair")
            case "track_sort":
                refused.append("\(id): sorting by criterion needs the live sort; drop it from the policy and give the order with organize_plan")
            case "create_aux":
                refused.append("\(id): an aux is never synthesized offline")
            default:
                refused.append("\(id): step kind \(kind) has no offline edit")
            }
        }
        guard refused.isEmpty else {
            throw failure("not applied, because \(refused.count) step(s) cannot be written offline: \(refused.joined(separator: "; "))")
        }
        guard !edits.isEmpty else { throw failure("the plan has no step to apply") }
        return edits
    }
}
