import CryptoKit
import Foundation
import MCP

/// #1688, #969, #970: organize a closed project in one call: names, colors, order and folder
/// stacks, planned first and then written to a new copy.
///
/// The plan is made by applying every step to the file's bytes in memory and reading the track
/// list back, so what the dry run lists is what the apply writes. A step the file editor cannot
/// write is listed as not possible, with the reason, and the others go on. The apply does not
/// take edits from the caller: it makes the plan again from the same file and the same options
/// and goes on only when the digest is the one the caller saw.
enum OfflineOrganize {
    static let schema = "logic_pro_mcp_organize_file_plan.v1"

    enum StepKind: String, CaseIterable, Sendable { case name, color, order, stack }

    /// Palette indices whose color was read off the window pictures Logic keeps in its own
    /// templates, beside each track's index in the same file (Hardwell and Boom Bap Masher).
    static let paletteIndex: [String: Int] = [
        "red": 73, "orange": 75, "yellow": 77, "green": 81, "cyan": 85, "blue": 16, "purple": 20, "pink": 24,
    ]

    static let stackName: [SessionOrganizePlanner.Group: String] = [
        .vocals: "Vocals", .drums: "Drums", .bass: "Bass", .guitars: "Guitars", .keys: "Keys",
        .orchestral: "Orchestral", .synths: "Synths", .fx: "FX",
    ]

    /// Logic instruments that name a kind of track by themselves, as the file editor names them.
    static let instrumentGroup: [String: SessionOrganizePlanner.Group] = [
        "Drum Kit Designer": .drums, "Studio Bass": .bass, "Studio Piano": .keys,
        "Studio Strings": .orchestral, "Studio Horns": .orchestral,
    ]

    /// The Library's folders by the kind of track their settings make: the folder names in Logic's
    /// `Resources/UniversalPatches` (build 7801) and those older projects carry, without their sorting
    /// number. A folder that holds several kinds ("Clean", "Electric", "Mix Bus") is not listed.
    static let patchFolderGroup: [String: SessionOrganizePlanner.Group] = {
        let folders: [SessionOrganizePlanner.Group: [String]] = [
            .drums: ["drums & percussion", "drums", "acoustic drums", "electronic drums", "drum machine", "percussion", "acoustic percussion",
                     "kick", "kicks", "snare", "snares", "hi-hat", "hi-hats", "cymbals", "toms", "claps", "shakers", "overheads", "stereo kit",
                     "kit pieces", "multi-channel kits"],
            .bass: ["bass", "edm bass"],
            .guitars: ["guitar", "acoustic guitar", "electric guitar"],
            .keys: ["keyboard", "keys", "piano", "acoustic piano", "electric piano", "electric pianos", "pianos and keyboards", "organ", "clavinet",
                    "mellotron"],
            .orchestral: ["strings", "studio strings", "section instruments", "brass", "woodwinds", "brass & woodwind", "studio horns", "harp",
                          "orchestral"],
            .synths: ["synthesizer", "synth", "synth layers", "layers", "lead", "pad", "arpeggiated", "soundscape", "plucked", "rhythmic"],
            .vocals: ["vocal", "voice", "choir"],
            .fx: ["sound effects", "arrangement fx"],
        ]
        return Dictionary(uniqueKeysWithValues: folders.flatMap { group, names in names.map { ($0, group) } })
    }()

    /// Folders whose settings also imitate other kinds: a Mellotron plays flutes and choirs, and the old
    /// "Pianos and Keyboards" holds basses. They suggest a kind, the setting's own name may correct it.
    static let broadPatchFolders: Set<String> = ["mellotron", "pianos and keyboards"]

    static func group(ofPatchFolder folder: String) -> (group: SessionOrganizePlanner.Group, sure: Bool)? {
        var name = folder.lowercased()
        if name.hasSuffix(" alias") { name.removeLast(" alias".count) }
        if let r = name.range(of: "^z?[0-9]+ ", options: .regularExpression) { name.removeSubrange(r) }
        name = name.trimmingCharacters(in: .whitespaces)
        return patchFolderGroup[name].map { ($0, !broadPatchFolders.contains(name)) }
    }

    /// The kind a Session Player type plays, by the words Logic builds the type from.
    static func group(ofPlayer type: String) -> SessionOrganizePlanner.Group? {
        let words: [(String, SessionOrganizePlanner.Group)] = [
            ("Drummer", .drums), ("Percussion", .drums), ("Bass", .bass), ("Piano", .keys), ("Keyboard", .keys), ("Synth", .synths), ("Pad", .synths),
        ]
        return words.first { type.contains($0.0) }?.1
    }

    /// One thing the file says about what a track is. What Logic recorded when it loaded a sound or made a
    /// region is `sure`; the track's name, which anybody can type, is not.
    struct Evidence: Equatable, Sendable {
        let signal: String
        let value: String
        let group: SessionOrganizePlanner.Group
        let sure: Bool

        var json: Value {
            .object(["signal": .string(signal), "value": .string(value), "group": .string(group.rawValue), "sure": .bool(sure)])
        }
    }

    /// The kind the evidence, highest rank first, gives: the first that is sure decides. With nothing
    /// sure all of it must agree.
    static func decide(_ evidence: [Evidence]) -> Evidence? {
        if let sure = evidence.first(where: \.sure) { return sure }
        return Set(evidence.map(\.group)).count == 1 ? evidence.first : nil
    }

    /// Everything the file says about the track, highest rank first: the Library patch of its strip, the
    /// Session Player regions on it, its instrument, then the patch's name and the track's.
    static func evidence(name: String, type: TrackType, patch: LogicProjectData.StripPatch?, players: [String], instrument: String?) -> [Evidence] {
        var found: [Evidence] = []
        if let patch, let g = group(ofPatchFolder: patch.folder) {
            found.append(Evidence(signal: "patch", value: "\(patch.folder)/\(patch.name)", group: g.group, sure: g.sure))
        }
        let kinds = players.compactMap { p in group(ofPlayer: p).map { (p, $0) } }
        if let first = kinds.first, Set(kinds.map(\.1)).count == 1 {
            found.append(Evidence(signal: "session_player_region", value: first.0, group: first.1, sure: true))
        }
        if let instrument, let g = instrumentGroup[instrument] {
            found.append(Evidence(signal: "instrument", value: instrument, group: g, sure: true))
        }
        if let patch, !found.contains(where: { $0.signal == "patch" && $0.sure }) {
            let c = SessionOrganizePlanner.classify(name: patch.name, type: type)
            if c.signal == .nameKeyword { found.append(Evidence(signal: "patch_name", value: patch.name, group: c.group, sure: true)) }
        }
        let c = SessionOrganizePlanner.classify(name: name, type: type)
        if c.signal == .nameKeyword { found.append(Evidence(signal: c.signal.rawValue, value: name, group: c.group, sure: false)) }
        return found
    }

    struct Override: Equatable, Sendable {
        let channel: String
        let group: SessionOrganizePlanner.Group?
        let name: String?
        let color: Int?
    }

    struct Options: Equatable, Sendable {
        var overrides: [Override] = []
        /// An exact order by channel label. Under each parent the listed tracks take, in this
        /// order, the places they hold now; tracks not listed keep theirs.
        var order: [String]?
        var steps = Set(StepKind.allCases)
        /// Summing stacks in place of folder stacks.
        var summing = false
    }

    /// A row of the arrange list as the plan or a readback shows it.
    struct Row: Equatable, Sendable {
        let name: String
        let channel: String?
        let color: Int?
        let depth: Int

        var json: Value {
            .object(["name": .string(name), "channel": channel.map(Value.string) ?? .null,
                     "color": color.map { .int($0) } ?? .null, "depth": .int(depth)])
        }
    }

    struct Step: Equatable {
        let id: String
        let kind: StepKind
        let channels: [String]
        let detail: [String: Value]
        let operations: [OfflineProjectEditor.Operation]
        /// Why the file editor cannot write it; nil when it can.
        let reason: String?

        var json: Value {
            var o = detail
            o["id"] = .string(id)
            o["kind"] = .string(kind.rawValue)
            o["channels"] = .array(channels.map(Value.string))
            o["possible"] = .bool(reason == nil)
            if let reason { o["reason"] = .string(reason) }
            return .object(o)
        }
    }

    struct Plan: Equatable {
        let sourceSHA256: String
        let steps: [Step]
        /// The track list once every edit of the request is written.
        var result: [Row]
        /// The answer of the dry run.
        let json: [String: Value]
        let digest: String

        var operations: [OfflineProjectEditor.Operation] { steps.filter { $0.reason == nil }.flatMap(\.operations) }
    }

    /// The file or the options are not the ones the plan was made from.
    struct Stale: Error, CustomStringConvertible { let description: String }

    static func failure(_ s: String) -> LogicProjectData.Failure { .outOfRange(s) }

    static func sha256(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Parameters

    static let optionKeys: Set<String> = ["overrides", "order", "steps", "stack_type"]

    static func parseOptions(_ params: [String: Value]) throws -> Options {
        func strings(_ key: String) throws -> [String]? {
            guard let value = params[key] else { return nil }
            guard case .array(let items) = value, !items.isEmpty else { throw failure("\(key) must be a non-empty array of texts") }
            let texts = items.compactMap(\.stringValue)
            guard texts.count == items.count, Set(texts).count == texts.count else { throw failure("\(key) must hold different texts") }
            return texts
        }
        var options = Options()
        if let names = try strings("steps") {
            let kinds = names.compactMap(StepKind.init(rawValue:))
            guard kinds.count == names.count else {
                throw failure("steps takes \(StepKind.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            options.steps = Set(kinds)
        }
        if let value = params["stack_type"] {
            guard ["folder", "summing"].contains(value.stringValue), options.steps.contains(.stack) else {
                throw failure("stack_type is folder (default) or summing, and needs the stack step")
            }
            options.summing = value.stringValue == "summing"
        }
        options.order = try strings("order")
        guard options.order == nil || options.steps.contains(.order) else { throw failure("order needs the order step; leave steps out or add it") }
        if let value = params["overrides"] {
            guard case .array(let entries) = value else { throw failure("overrides must be an array") }
            for entry in entries {
                guard case .object(let o) = entry, Set(o.keys).isSubset(of: ["channel", "group", "name", "color"]),
                      let channel = o["channel"]?.stringValue, !channel.isEmpty, o.count > 1,
                      !options.overrides.contains(where: { $0.channel == channel }) else {
                    throw failure("each override is {channel, group?, name?, color?} with at least one of the last three, once per channel")
                }
                var group: SessionOrganizePlanner.Group?
                if let raw = o["group"] {
                    group = raw.stringValue.flatMap(SessionOrganizePlanner.Group.init(rawValue:))
                    guard group != nil else {
                        throw failure("a group is one of \(SessionOrganizePlanner.Group.allCases.map(\.rawValue).joined(separator: ", "))")
                    }
                }
                var name: String?
                if let raw = o["name"] {
                    guard let text = raw.stringValue else { throw failure("an override name must be a text") }
                    _ = try LogicProjectData.trackNameBytes(text)
                    name = text
                }
                var color: Int?
                if let raw = o["color"] {
                    color = raw.intValue ?? raw.stringValue.flatMap { paletteIndex[$0] }
                    guard let c = color, (0...255).contains(c) else {
                        throw failure("a color is a palette index 0-255 or one of \(paletteIndex.keys.sorted().joined(separator: ", "))")
                    }
                }
                options.overrides.append(Override(channel: channel, group: group, name: name, color: color))
            }
        }
        return options
    }

    // MARK: - Plan

    /// The arrange list without the row that closes it.
    static func rows(_ data: LogicProjectData) throws -> [Row] {
        let colors = Dictionary(data.trackObjects().map { ($0.objectID, $0.colour) }, uniquingKeysWith: { a, _ in a })
        return data.arrangeRows(try data.arrangeRun()).dropLast().map {
            Row(name: $0.name ?? "", channel: $0.label, color: colors[$0.objectID], depth: $0.depth)
        }
    }

    private struct Track {
        let channel: String
        let name: String
        let color: Int
        let topLevel: Bool
        let group: SessionOrganizePlanner.Group
    }

    static func plan(_ original: LogicProjectData, options: Options) throws -> Plan {
        try original.requireSupportedFormat()
        let sha = sha256(original.bytes)
        let list = original.arrangeRows(try original.arrangeRun())
        let arrange = Array(list.dropLast())
        let stacks = LogicProjectData.trackStacks(list)
        let headers = Set(stacks.map(\.objectID))
        let overrides = Dictionary(options.overrides.map { ($0.channel, $0) }, uniquingKeysWith: { a, _ in a })
        let slots = (try? original.insertSlotsByOwner()) ?? [:]
        let channels = original.channels(), regions = original.regions()
        let patches = original.stripPatches(), players = original.sessionPlayerTypes()

        // A channel names a track only when one in-use channel and one row carry it.
        var addressable = Set<String>()
        for label in Set(arrange.compactMap(\.label)) where arrange.filter({ $0.label == label }).count == 1 {
            if (try? original.trackObject(forChannel: label)) != nil { addressable.insert(label) }
        }

        var tracks: [Track] = [], trackJSON: [Value] = [], leftAlone: [Value] = [], unclassified = 0
        for (index, row) in arrange.enumerated() {
            let name = row.name ?? ""
            func leave(_ reason: String) {
                leftAlone.append(.object(["row": .int(index + 1), "name": .string(name),
                                          "channel": row.label.map(Value.string) ?? .null, "reason": .string(reason)]))
            }
            guard let label = row.label, addressable.contains(label) else { leave("no channel of its own could be read for this row"); continue }
            if headers.contains(row.objectID) { leave("existing stack: kept with everything in it"); continue }
            let type: TrackType
            if label.hasPrefix("Audio ") { type = .audio } else if label.hasPrefix("Inst ") { type = .softwareInstrument } else {
                leave("not an audio or software instrument track"); continue
            }
            let owner = channels.first { $0.label == label }?.owner
            let instrument = owner.flatMap { slots[$0] }?.first(where: \.instrument)?.name
            let mine = regions.filter { $0.trackObject == row.objectID }
            let evidence = Self.evidence(name: name, type: type, patch: owner.flatMap { patches[$0] },
                                         players: mine.compactMap { $0.kind == .audio ? nil : players[$0.slot] }, instrument: instrument)
            let decided = decide(evidence)
            let group: SessionOrganizePlanner.Group, signal: String
            if let g = overrides[label]?.group { (group, signal) = (g, "override") } else { (group, signal) = (decided?.group ?? .other, decided?.signal ?? "none") }
            if signal == SessionOrganizePlanner.Signal.none.rawValue {
                unclassified += 1
                let said = evidence.map { "\($0.signal) \"\($0.value)\" says \($0.group.rawValue)" }.joined(separator: ", ")
                leave((said.isEmpty ? "kind not recognized" : "nothing sure speaks for a kind, and what there is disagrees (\(said))")
                    + ": place, color and stack stay as they are; name it with overrides")
            }
            let color = (try? original.trackObject(forChannel: label).colour) ?? 0
            tracks.append(Track(channel: label, name: name, color: color, topLevel: row.depth == 0, group: group))
            trackJSON.append(.object(["row": .int(index + 1), "channel": .string(label), "name": .string(name),
                                      "type": .string(type.rawValue), "group": .string(group.rawValue), "signal": .string(signal),
                                      "evidence": .array(evidence.map(\.json)), "disagree": .bool(Set(evidence.map(\.group)).count > 1),
                                      "regions": .object(["audio": .int(mine.filter { $0.kind == .audio }.count),
                                                          "midi": .int(mine.filter { $0.kind != .audio && players[$0.slot] == nil }.count),
                                                          "session_player": .int(mine.filter { $0.kind != .audio && players[$0.slot] != nil }.count)])]))
        }
        let known = Set(tracks.map(\.channel))
        if let unknown = options.overrides.map(\.channel).first(where: { !known.contains($0) }) {
            throw failure("overrides: \(unknown) is not a track this plan can change")
        }
        if let unknown = options.order?.first(where: { !addressable.contains($0) }) {
            throw failure("order: \(unknown) is not a track or stack in this project's track list")
        }

        var data = original
        var steps: [Step] = []
        /// Tries the step on the working copy: what cannot be written changes nothing.
        func add(_ kind: StepKind, _ channels: [String], _ detail: [String: Value],
                 _ operations: [OfflineProjectEditor.Operation], also: (LogicProjectData) -> [OfflineProjectEditor.Operation] = { _ in [] }) {
            var trial = data
            var all = operations, reason: String?
            do {
                for op in operations { try op.apply(to: &trial) }
                let more = also(trial)
                for op in more { try op.apply(to: &trial) }
                all += more
                data = trial
            } catch { reason = "\(error)" }
            steps.append(Step(id: "\(kind.rawValue)-\(steps.count + 1)", kind: kind, channels: channels, detail: detail,
                              operations: all, reason: reason))
        }

        if options.steps.contains(.name) {
            var assigned = Set(options.overrides.compactMap(\.name))
            var used = arrange.compactMap(\.name)
            for t in tracks {
                let others = arrange.filter { $0.label != t.channel }.compactMap(\.name).map(SessionOrganizePlanner.cleanName)
                let cleaned = SessionOrganizePlanner.clean(t.name, taken: assigned.union(others))
                let given = overrides[t.channel]?.name
                let name = given ?? cleaned.name
                assigned.insert(name)
                if given == nil, let reason = cleaned.left {
                    leftAlone.append(.object(["name": .string(t.name), "channel": .string(t.channel), "reason": .string(reason)]))
                }
                guard !name.isEmpty, !name.utf8.elementsEqual(t.name.utf8) else { continue }
                let detail: [String: Value] = ["from": .string(t.name), "to": .string(name),
                                               "rules": .array((given != nil ? ["override"] : cleaned.rules).map(Value.string))]
                if given == nil, used.contains(name) {
                    steps.append(Step(id: "name-\(steps.count + 1)", kind: .name, channels: [t.channel], detail: detail, operations: [],
                                      reason: "another track already has this name"))
                    continue
                }
                used.append(name)
                add(.name, [t.channel], detail, [.trackName(channel: t.channel, name: name)])
            }
        }
        func groupColor(_ g: SessionOrganizePlanner.Group) -> Int? { SessionOrganizePlanner.groupColor[g].flatMap { paletteIndex[$0] } }
        if options.steps.contains(.color) {
            for t in tracks {
                guard let color = overrides[t.channel]?.color ?? groupColor(t.group), color != t.color else { continue }
                add(.color, [t.channel], ["from": .int(t.color), "to": .int(color)], [.trackColour(channel: t.channel, index: color)])
            }
        }
        if options.steps.contains(.order) {
            let rank = SessionOrganizePlanner.Group.allCases
            // Every set of rows under one parent, in list order: nil is the top level.
            var parent: [Int: Int] = [:]
            for s in stacks { for key in s.members { parent[key] = s.objectID } }
            var parents: [Int?] = []
            for row in arrange where !parents.contains(parent[row.key]) { parents.append(parent[row.key]) }
            for p in parents {
                let siblings = arrange.filter { parent[$0.key] == p && (p != nil || $0.depth == 0) }
                let wanted: [Int]
                if let order = options.order {
                    wanted = order.compactMap { label in siblings.firstIndex { $0.label == label } }
                } else if p == nil {
                    let place = Dictionary(tracks.map { ($0.channel, $0.group) }, uniquingKeysWith: { a, _ in a })
                    wanted = siblings.indices.filter { place[siblings[$0].label ?? ""].map { $0 != .other } ?? false }.sorted { a, b in
                        let x = rank.firstIndex(of: place[siblings[a].label!]!)!, y = rank.firstIndex(of: place[siblings[b].label!]!)!
                        return x == y ? a < b : x < y
                    }
                } else { continue }
                for move in moves(count: siblings.count, wanted: wanted) {
                    let row = siblings[move.item], anchor = siblings[move.anchor]
                    guard let channel = row.label, let beside = anchor.label, addressable.contains(beside) else {
                        steps.append(Step(id: "order-\(steps.count + 1)", kind: .order, channels: [row.label ?? ""], detail: [:], operations: [],
                                          reason: "the row beside its place has no channel of its own"))
                        continue
                    }
                    add(.order, [channel], ["name": .string(row.name ?? ""), move.before ? "before" : "after": .string(beside)],
                        [.trackMove(channel: channel, target: beside, before: move.before)])
                }
            }
        }
        if options.steps.contains(.stack) {
            for g in SessionOrganizePlanner.Group.allCases {
                guard let title = stackName[g] else { continue }
                let members = tracks.filter { $0.topLevel && $0.group == g }.map(\.channel)
                guard members.count > 1 else { continue }
                var detail: [String: Value] = ["name": .string(title), "stack": .string(options.summing ? "summing" : "folder")]
                if stacks.contains(where: { s in s.depth == 0 && arrange.contains { $0.objectID == s.objectID && $0.name == title } }) {
                    steps.append(Step(id: "stack-\(steps.count + 1)", kind: .stack, channels: members, detail: detail, operations: [],
                                      reason: "a stack named \(title) is there already, and a track cannot be put into an existing stack"))
                    continue
                }
                let before = Set(((try? rows(data)) ?? []).compactMap(\.channel))
                if options.summing {
                    // The members play through the stack's strip: what each fed before is told.
                    let outputs = members.compactMap { c in (try? data.routedChannel(c)).map { (c, data.routing(of: $0).output) } }
                    detail["members_output_before"] = .object(Dictionary(outputs.map { ($0.0, .string($0.1)) }, uniquingKeysWith: { a, _ in a }))
                }
                add(.stack, members, detail, [.trackStack(name: title, members: members, summing: options.summing)]) { made in
                    guard options.steps.contains(.color), let color = groupColor(g),
                          let header = ((try? rows(made)) ?? []).compactMap(\.channel).first(where: { !before.contains($0) }) else { return [] }
                    return [.trackColour(channel: header, index: color)]
                }
            }
        }

        let result = try rows(data)
        var body: [String: Value] = [
            "schema": .string(schema), "execution_mode": .string("dry_run_only"), "write_attempted": .bool(false),
            "source_sha256": .string(sha), "tracks": .array(trackJSON), "left_alone": .array(leftAlone),
            "steps": .array(steps.map(\.json)), "result": .array(result.map(\.json)),
            "track_count": .int(arrange.count), "unclassified_count": .int(unclassified),
            "unclassified_ratio": .double(tracks.isEmpty ? 0 : Double(unclassified) / Double(tracks.count)),
            "possible_step_count": .int(steps.filter { $0.reason == nil }.count),
        ]
        let digest = try OfflineSessionRepair.digest(of: body)
        body["digest"] = .string(digest)
        return Plan(sourceSHA256: sha, steps: steps, result: result, json: body, digest: digest)
    }

    /// The moves that put the items `wanted` (indices of `count` siblings), in that order, into the
    /// places they hold now. Only wanted items move; each goes beside the one it follows.
    static func moves(count: Int, wanted: [Int]) -> [(item: Int, anchor: Int, before: Bool)] {
        let places = wanted.sorted(), listed = Set(wanted)
        var target = Array(0..<count)
        for (place, item) in zip(places, wanted) { target[place] = item }
        var current = Array(0..<count), out: [(item: Int, anchor: Int, before: Bool)] = []
        for (place, item) in target.enumerated() where listed.contains(item) {
            let from = current.firstIndex(of: item)!
            current.remove(at: from)
            let to = place == 0 ? 0 : current.firstIndex(of: target[place - 1])! + 1
            if from != to { out.append(place == 0 ? (item, current[0], true) : (item, target[place - 1], false)) }
            current.insert(item, at: to)
        }
        return out
    }

    /// `organize_plan { path }`: the dry run, with the object `offline_edit` takes to apply it.
    static func dryRun(path: String, params: [String: Value]) throws -> [String: Value] {
        let options = try parseOptions(params)
        let plan = try plan(try OfflineProjectEditor.load(URL(fileURLWithPath: path)), options: options)
        var json = plan.json
        var apply = params.filter { optionKeys.contains($0.key) }
        apply["digest"] = .string(plan.digest)
        json["source"] = .string(path)
        json["apply"] = .object(["mode": .string("organize"), "source": .string(path), "organize_plan": .object(apply)])
        return json
    }

    // MARK: - Apply

    /// The request for `mode: organize`, or a session repair's edits followed by the organize plan.
    /// The digest the caller saw must be the one the file and the options give now.
    static func request(source: String, destination: String, applying value: Value?,
                        after repair: [OfflineProjectEditor.Operation] = []) throws -> OfflineProjectEditor.Request {
        guard case .object(let object)? = value, let digest = object["digest"]?.stringValue,
              Set(object.keys).isSubset(of: optionKeys.union(["digest"])) else {
            throw failure("organize_plan must be the object organize_plan returned as apply.organize_plan: digest and the options it was made with")
        }
        let original = try OfflineProjectEditor.load(URL(fileURLWithPath: source))
        var plan = try plan(original, options: try parseOptions(object))
        guard plan.digest == digest else {
            throw Stale(description: "the project file or the options are not the ones this plan was made from; run organize_plan again. Nothing was written")
        }
        guard !plan.operations.isEmpty else { throw failure("the plan has no step to write; the project is organized already") }
        if !repair.isEmpty {
            var renamed: [String: String] = [:]
            for case let .trackName(c, n) in repair { renamed[c] = n }
            for case let .trackName(c, n) in plan.operations where renamed[c].map({ $0 != n }) ?? false {
                throw failure("the repair and the organize plan name \(c) differently; leave name out of the organize steps or give the same name")
            }
            var data = original
            for op in repair + plan.operations { try op.apply(to: &data) }
            plan.result = try rows(data)
        }
        return OfflineProjectEditor.Request(source: source, destination: destination, owned: false,
                                            operations: repair + plan.operations, organize: plan)
    }

    private static func status(_ step: Step, _ value: String) -> [String: Any] {
        ["id": step.id, "status": value, "reason": step.reason as Any? ?? NSNull()]
    }

    /// The answer when no copy was written: every step waits.
    static func notRun(_ plan: Plan) -> [String: Any] {
        ["digest": plan.digest, "matches_plan": false, "step_status": plan.steps.map { status($0, "not_run") }]
    }

    /// The written copy's track list as Logic saved it, against the plan's.
    static func readback(_ plan: Plan, path: String) -> (json: [String: Any], matches: Bool) {
        let read = (try? OfflineProjectEditor.load(URL(fileURLWithPath: path))).flatMap { try? rows($0) }
        func done(_ step: Step) -> Bool {
            guard step.reason == nil, let read else { return false }
            let now = Dictionary(read.map { ($0.channel ?? "", $0) }, uniquingKeysWith: { a, _ in a })
            switch step.kind {
            case .name: return step.channels.allSatisfy { now[$0].map { .string($0.name) } == step.detail["to"] }
            case .color: return step.channels.allSatisfy { now[$0]?.color.map { .int($0) } == step.detail["to"] }
            case .order, .stack:
                return read.map(\.channel) == plan.result.map(\.channel) && read.map(\.depth) == plan.result.map(\.depth)
            }
        }
        let matches = read == plan.result
        var json: [String: Any] = [
            "digest": plan.digest, "matches_plan": matches,
            "step_status": plan.steps.map { status($0, $0.reason != nil ? "not_run" : done($0) ? "done" : "failed") },
            "steps_in_file": plan.steps.filter(done).map(\.id),
            "steps_not_in_file": plan.steps.filter { !done($0) }.map { ["id": $0.id, "reason": $0.reason ?? "not read back from the file"] },
        ]
        json["result"] = read.map { $0.map { r -> [String: Any] in
            ["name": r.name, "channel": r.channel as Any? ?? NSNull(), "color": r.color as Any? ?? NSNull(), "depth": r.depth]
        } } ?? NSNull()
        return (json, matches)
    }
}
