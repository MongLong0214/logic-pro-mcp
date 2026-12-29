import AudioToolbox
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
        "Vintage Electric Piano": .keys, "Vintage B3 Organ": .keys, "Vintage Clav": .keys,
        "Ultrabeat": .drums, "Drum Synth": .drums,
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

    /// The kind the evidence, highest rank first, gives: all sure signs must agree. With nothing
    /// sure all of it must agree.
    static func decide(_ evidence: [Evidence]) -> Evidence? {
        let sure = evidence.filter(\.sure)
        if let first = sure.first { return sure.allSatisfy { $0.group == first.group } ? first : nil }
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
        for first in kinds {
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
        var exclude: Set<String> = []
        var groupOrder = SessionOrganizePlanner.Group.allCases
        var groupColors: [SessionOrganizePlanner.Group: Int] = [:]

        var palette: [String: Int] {
            var result = SessionOrganizePlanner.groupColor.reduce(into: [String: Int]()) { colors, pair in
                colors[pair.key.rawValue] = paletteIndex[pair.value]
            }
            for (group, color) in groupColors { result[group.rawValue] = color }
            return result
        }
    }

    /// A row of the arrange list as the plan or a readback shows it.
    struct Row: Equatable, Sendable {
        let name: String
        let channel: String?
        let color: Int?
        let depth: Int
        var uuid: [UInt8]? = nil
        var rowID: [UInt8] = []

        static func == (lhs: Row, rhs: Row) -> Bool {
            lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.channel == rhs.channel &&
                lhs.color == rhs.color && lhs.depth == rhs.depth
        }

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
        let originalIDs: Set<[UInt8]>
        let originalRows: Set<[UInt8]>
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

    static let optionKeys: Set<String> = ["group_colors", "group_order", "exclude", "overrides", "order", "steps", "stack_type"]

    static func paletteNumber(_ value: Value) -> Int? {
        switch value {
        case .int(let index) where (1...96).contains(index): return index
        case .string(let name): return paletteIndex[name]
        default: return nil
        }
    }

    static func parseOptions(_ params: [String: Value]) throws -> Options {
        func strings(_ key: String) throws -> [String]? {
            guard let value = params[key] else { return nil }
            guard case .array(let items) = value, key == "exclude" || key == "group_order" || !items.isEmpty else { throw failure("\(key) must be a non-empty array of texts") }
            let texts = items.compactMap(\.stringValue)
            guard texts.count == items.count, Set(texts).count == texts.count else { throw failure("\(key) must hold different texts") }
            return texts
        }
        var options = Options()
        options.exclude = Set(try strings("exclude") ?? [])
        guard options.exclude.count <= 256 else { throw failure("exclude takes at most 256 entries") }
        if let names = try strings("steps") {
            let kinds = names.compactMap(StepKind.init(rawValue:))
            guard kinds.count == names.count else {
                throw failure("steps takes \(StepKind.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            options.steps = Set(kinds)
        }
        if let names = try strings("group_order") {
            let groups = names.compactMap(SessionOrganizePlanner.Group.init(rawValue:))
            guard options.steps.contains(.order), groups.count == names.count, !groups.contains(.other) else {
                throw failure("group_order needs the order step and known groups except other")
            }
            options.groupOrder = groups + options.groupOrder.filter { !groups.contains($0) }
        }
        if let value = params["group_colors"] {
            guard options.steps.contains(.color), case .object(let colors) = value else {
                throw failure("group_colors needs the color step and an object of palette colors")
            }
            for (key, value) in colors {
                guard let group = SessionOrganizePlanner.Group(rawValue: key), let index = paletteNumber(value) else {
                    throw failure("Use a known group and a palette name or number from 1 to 96")
                }
                options.groupColors[group] = index
            }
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
                      !options.exclude.contains(channel), !options.overrides.contains(where: { $0.channel == channel }) else {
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
        let objects = Dictionary(grouping: data.trackObjects(), by: \.objectID)
        let run = try data.arrangeRun()
        return zip(run, data.arrangeRows(run).dropLast()).map { index, row in
            let offset = data.records[index].payload + LogicProjectData.TrackAdd.rowUUIDAt
            let rowID = Array(data.bytes[offset..<(offset + 16)])
            guard let hits = objects[row.objectID], hits.count == 1, let object = hits.first else {
                return Row(name: "", channel: nil, color: nil, depth: row.depth, rowID: rowID)
            }
            return Row(name: row.name ?? "", channel: row.label, color: object.colour, depth: row.depth, uuid: object.uuid, rowID: rowID)
        }
    }

    private struct Track {
        let channel: String
        let name: String
        let color: Int
        let topLevel: Bool
        let classified: Bool
        let group: SessionOrganizePlanner.Group
    }

    // A slot's short display name can be supplied by a different manufacturer.
    // Only Logic's coded components have a measured group mapping.
    static func instrumentName(_ identity: OfflinePlugins.Identity) -> String? {
        if case .au(let type, let subtype, let manufacturer) = identity {
            guard type == "aumu" || type == "augn", subtype.utf8.count == 4, manufacturer.utf8.count == 4 else { return nil }
            if manufacturer == OfflinePlugins.codedMaker, type == "aumu" {
                let names = Set(OfflinePlugins.codedNames.filter { $0.key.hasPrefix(subtype) }.values)
                return names.count == 1 ? names.first : nil
            }
            // Resolve a non-native AU by all three exact codes, without loading it.
            func code(_ text: String) -> UInt32 { text.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } }
            var description = AudioComponentDescription(componentType: code(type), componentSubType: code(subtype),
                componentManufacturer: code(manufacturer), componentFlags: 0, componentFlagsMask: 0)
            var registered: Unmanaged<CFString>?
            guard description.componentSubType != 0, description.componentManufacturer != 0,
                  let component = AudioComponentFindNext(nil, &description),
                  AudioComponentFindNext(component, &description) == nil,
                  AudioComponentCopyName(component, &registered) == noErr, let registered else { return nil }
            let full = registered.takeRetainedValue() as String
            let label = full.components(separatedBy: ": ").last ?? full
            return instrumentGroup[label] == nil ? nil : label
        }
        if case .nativeType(let type) = identity { return OfflinePlugins.nativeInstrumentNames[type] }
        guard case .coded(let code, let variant?) = identity else { return nil }
        return OfflinePlugins.codedNames[code + String(variant)]
    }

    static func instruments(_ data: LogicProjectData) -> [Int: OfflinePlugins.Identity] {
        let records = OfflinePlugins.records(data.bytes)
        guard let base = try? OfflinePlugins.propertyKeyBase(records) else { return [:] }
        let first = OfflinePlugins.slotIndexBase(records)
        let slots = records.filter {
            OfflinePlugins.isPluginSlot($0, base: base, first: first) && OfflinePlugins.isInstrumentPlugin($0.payload)
        }
        return Dictionary(grouping: slots, by: \.owner).compactMapValues { candidates in
            guard candidates.count == 1 else { return nil }
            let payload = candidates[0].payload
            let identity = OfflinePlugins.pluginIdentity(payload)
            if case .au(_, let subtype, let manufacturer)? = identity {
                guard let header = OfflinePlugins.slotHeader(payload),
                      header.maker == manufacturer, header.codeLetters == subtype else { return nil }
            }
            return identity
        }
    }

    static func component(_ identity: OfflinePlugins.Identity) -> Value? {
        switch identity {
        case .au(let type, let subtype, let manufacturer):
            guard ["aumu", "augn"].contains(type), subtype.utf8.count == 4, manufacturer.utf8.count == 4 else { return nil }
            return .object(["type": .string(type), "subtype": .string(subtype), "manufacturer": .string(manufacturer)])
        case .coded(let code, let variant?):
            return .object(["manufacturer": .string(OfflinePlugins.codedMaker), "code": .string(code), "variant": .int(variant)])
        case .nativeType(let type):
            return .object(["manufacturer": .string(OfflinePlugins.nativeMaker), "code": .string(String(type))])
        default: return nil
        }
    }

    static func identity(_ path: String) throws -> Value {
        let url = OfflineProjectEditor.canonical(URL(fileURLWithPath: path))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let device = attrs[.systemNumber] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber,
              attrs[.type] as? FileAttributeType == .typeDirectory else { throw failure("unknown bundle identity") }
        return .object(["path": .string(url.path), "device": .string(device.stringValue), "inode": .string(inode.stringValue)])
    }

    /// ProjectData channel identifiers are independent of Logic's UI language.
    static func trackType(forChannel label: String) -> TrackType? {
        if label.hasPrefix("Audio ") { return .audio }
        if label.hasPrefix("Inst ") { return .softwareInstrument }
        return nil
    }

    static func plan(_ original: LogicProjectData, options: Options, source: String? = nil) throws -> Plan {
        try original.requireSupportedFormat()
        let sha = sha256(original.bytes)
        let list = original.arrangeRows(try original.arrangeRun())
        let arrange = Array(list.dropLast())
        let stacks = LogicProjectData.trackStacks(list)
        let headers = Set(stacks.map(\.objectID))
        let titles = Set(arrange.filter { $0.depth == 0 && headers.contains($0.objectID) }.compactMap(\.name))
        let existing = Set(stackName.compactMap { titles.contains($0.value) ? $0.key : nil })
        let overrides = Dictionary(options.overrides.map { ($0.channel, $0) }, uniquingKeysWith: { a, _ in a })
        let identities = instruments(original)
        let channels = original.channels(), regions = original.regions()
        let patches = original.stripPatches(), players = original.sessionPlayerTypes()

        // A channel names a track only when one in-use channel and one row carry it.
        let bindings = Dictionary(grouping: original.routedChannels().filter(\.inUse), by: \.own)
        let objects = Dictionary(grouping: original.trackObjects(), by: \.objectID)
        var addressable = Set<String>()
        for label in Set(arrange.compactMap(\.label)) where arrange.filter({ $0.label == label }).count == 1 {
            guard let object = try? original.trackObject(forChannel: label),
                  objects[object.objectID]?.count == 1, bindings[object.uuid]?.count == 1,
                  arrange.first(where: { $0.label == label })?.objectID == object.objectID else { continue }
            addressable.insert(label)
        }

        var tracks: [Track] = [], trackJSON: [Value] = [], leftAlone: [Value] = [], unclassified = 0
        guard options.exclude.isSubset(of: addressable) else { throw failure("exclude contains an unknown channel") }
        var assigned = Set(options.overrides.compactMap(\.name))
        var finalNames: [String: String] = [:]
        var cleanups: [String: SessionOrganizePlanner.CleanedName] = [:]
        for (index, row) in arrange.enumerated() {
            if let hits = objects[row.objectID], hits.count > 1 {
                leftAlone.append(.object(["row": .int(index + 1), "name": .null, "channel": .null,
                    "reason": .string("track object unread: multiple Environment records for one arrange row")]))
                continue
            }
            let name = row.name ?? ""
            func leave(_ reason: String) {
                leftAlone.append(.object(["row": .int(index + 1), "name": .string(name),
                                          "channel": row.label.map(Value.string) ?? .null, "reason": .string(reason)]))
            }
            guard let label = row.label, addressable.contains(label) else { leave("no channel of its own could be read for this row"); continue }
            if options.exclude.contains(label) { leave("excluded_by_request"); continue }
            if row.depth > 0 && overrides[label] == nil { leave("existing_stack_member"); continue }
            if headers.contains(row.objectID) { leave("existing stack: kept with everything in it"); continue }
            guard let type = trackType(forChannel: label) else {
                leave("not an audio or software instrument track"); continue
            }
            let owner = channels.first { $0.label == label }?.owner
            let identity = type == .softwareInstrument ? owner.flatMap { identities[$0] } : nil
            let instrument = identity.flatMap(instrumentName)
            let codes = identity.flatMap(component)
            let unread: Value = type == .softwareInstrument && codes == nil
                ? .string("no unique instrument slot with consistent component codes") : .null
            let mine = regions.filter { $0.trackObject == row.objectID }
            let others = arrange.filter { $0.label != label }.compactMap(\.name).map(SessionOrganizePlanner.cleanName)
            let cleaned = SessionOrganizePlanner.clean(name, taken: assigned.union(others))
            let candidate = overrides[label]?.name ?? (row.depth == 0 && options.steps.contains(.name) ? cleaned.name : name)
            let evidence = Self.evidence(name: candidate, type: type, patch: owner.flatMap { patches[$0] },
                                         players: mine.compactMap { $0.kind == .audio ? nil : players[$0.slot] }, instrument: instrument)
            let decided = type == .softwareInstrument && !evidence.contains(where: { $0.sure }) ? nil : decide(evidence)
            let group: SessionOrganizePlanner.Group, signal: String
            if let g = overrides[label]?.group { (group, signal) = (g, "override") } else { (group, signal) = (decided?.group ?? .other, decided?.signal ?? "none") }
            if signal == SessionOrganizePlanner.Signal.none.rawValue {
                unclassified += 1
                let said = evidence.map { "\($0.signal) \"\($0.value)\" says \($0.group.rawValue)" }.joined(separator: ", ")
                leave((said.isEmpty ? "kind not recognized" : "signs disagree (\(said))")
                    + ": no automatic changes; explicit overrides and order still apply")
            }
            let final = overrides[label]?.name ?? (signal == "none" ? name : candidate)
            finalNames[label] = final
            cleanups[label] = cleaned
            assigned.insert(final)
            let color = try original.trackObject(forChannel: label).colour
            tracks.append(Track(channel: label, name: name, color: color, topLevel: row.depth == 0, classified: signal != "none", group: group))
            trackJSON.append(.object(["row": .int(index + 1), "channel": .string(label), "name": .string(name),
                                      "type": .string(type.rawValue), "group": .string(group.rawValue), "signal": .string(signal),
                                      "instrument_component": codes ?? .null, "instrument_component_unread": unread,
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

        if let conflict = SessionOrganizePlanner.duplicates(arrange.enumerated().map { index, row in
            let name = row.name ?? ""
            return (row.label ?? "row_\(index + 1)", name, row.label.flatMap { finalNames[$0] } ?? name)
        }) { throw conflict }
        for t in tracks {
            guard let name = finalNames[t.channel], let cleaned = cleanups[t.channel] else { continue }
            let given = overrides[t.channel]?.name
            if t.topLevel, options.steps.contains(.name), given == nil, let reason = cleaned.left {
                leftAlone.append(.object(["name": .string(t.name), "channel": .string(t.channel), "reason": .string(reason)]))
            }
            guard !name.isEmpty, !name.utf8.elementsEqual(t.name.utf8) else { continue }
            let detail: [String: Value] = ["from": .string(t.name), "to": .string(name),
                                           "rules": .array((given != nil ? ["override"] : cleaned.rules).map(Value.string))]
            add(.name, [t.channel], detail, [.trackName(channel: t.channel, name: name)])
        }
        let palette = options.palette
        if options.steps.contains(.color) {
            for t in tracks {
                guard let color = overrides[t.channel]?.color ?? (t.topLevel ? palette[t.group.rawValue] : nil), color != t.color else { continue }
                add(.color, [t.channel], ["from": .int(t.color), "to": .int(color)], [.trackColour(channel: t.channel, index: color)])
            }
        }
        if options.steps.contains(.order) {
            let rank = options.groupOrder
            // Every set of rows under one parent, in list order: nil is the top level.
            var parent: [Int: Int] = [:]
            for s in stacks { for key in s.members { parent[key] = s.objectID } }
            var parents: [Int?] = []
            for row in arrange where !parents.contains(parent[row.key]) { parents.append(parent[row.key]) }
            for p in parents {
                let siblings = arrange.filter { parent[$0.key] == p && (p != nil || $0.depth == 0) }
                let wanted: [Int]
                if let order = options.order {
                    wanted = order.filter { !options.exclude.contains($0) }.compactMap { label in siblings.firstIndex { $0.label == label } }
                } else if p == nil {
                    let place = Dictionary(tracks.map { ($0.channel, $0.group) }, uniquingKeysWith: { a, _ in a })
                    wanted = siblings.indices.filter { place[siblings[$0].label ?? ""].map { $0 != .other && !existing.contains($0) } ?? false }.sorted { a, b in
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
            for g in options.groupOrder where !existing.contains(g) {
                guard let title = stackName[g] else { continue }
                let members = tracks.filter { $0.topLevel && $0.group == g }.map(\.channel)
                guard members.count > 1 else { continue }
                var detail: [String: Value] = ["name": .string(title), "stack": .string(options.summing ? "summing" : "folder")]
                let before = Set(((try? rows(data)) ?? []).compactMap(\.channel))
                if options.summing {
                    // The members play through the stack's strip: what each fed before is told.
                    let outputs = members.compactMap { c in (try? data.routedChannel(c)).map { (c, data.routing(of: $0).output) } }
                    detail["members_output_before"] = .object(Dictionary(outputs.map { ($0.0, .string($0.1)) }, uniquingKeysWith: { a, _ in a }))
                }
                add(.stack, members, detail, [.trackStack(name: title, members: members, summing: options.summing)]) { made in
                    guard options.steps.contains(.color), let color = palette[g.rawValue],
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
        if let source {
            body["source"] = .string(source)
            body["bundle_identity"] = try identity(source)
        }
        body["group_order"] = .array(options.groupOrder.map { .string($0.rawValue) })
        body["group_colors"] = .object(palette.mapValues(Value.int))
        body["options"] = .object([
            "steps": .array(options.steps.map(\.rawValue).sorted().map(Value.string)),
            "summing": .bool(options.summing),
            "exclude": .array(options.exclude.sorted().map(Value.string)),
            "order": options.order.map { .array($0.map(Value.string)) } ?? .null,
            "overrides": .array(options.overrides.map { item in
                .object(["channel": .string(item.channel), "name": item.name.map(Value.string) ?? .null,
                         "group": item.group.map { .string($0.rawValue) } ?? .null,
                         "color": item.color.map(Value.int) ?? .null])
            }),
        ])
        let digest = try OfflineSessionRepair.digest(of: body)
        body["digest"] = .string(digest)
        return Plan(sourceSHA256: sha, originalIDs: Set(original.trackObjects().map(\.uuid)),
                    originalRows: Set(try rows(original).map(\.rowID)), steps: steps, result: result, json: body, digest: digest)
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

    // Resolve only the outer bundle for the editor's package checks. Keep the
    // caller's path in the plan so a redirected link cannot authorize a copy.
    private static func loadPlan(_ path: String, options: Options) throws -> (LogicProjectData, Plan) {
        let bundle = OfflineProjectEditor.canonical(URL(fileURLWithPath: path))
        let before = try identity(bundle.path)
        let data = try OfflineProjectEditor.load(bundle)
        let result = try plan(data, options: options, source: path)
        guard result.json["bundle_identity"] == before else {
            throw Stale(description: "the project changed while planning; run organize_plan again. Nothing was written")
        }
        return (data, result)
    }

    /// `organize_plan { path }`: the dry run, with the object `offline_edit` takes to apply it.
    static func dryRun(path: String, params: [String: Value], changesOnly: Bool = false) throws -> [String: Value] {
        let options = try parseOptions(params)
        let (_, plan) = try loadPlan(path, options: options)
        var json = plan.json
        let possible = plan.steps.filter { $0.reason == nil }
        let changed = Set(possible.flatMap(\.channels))
        let blocked = Set(plan.steps.filter { $0.reason != nil }.flatMap(\.channels)).subtracting(changed)
        let stacks = possible.filter { $0.kind == .stack }.count
        var first: [Value] = [], rest: [Value] = []
        var unknown = 0
        let excluded = json["left_alone"]?.arrayValue ?? []
        var rows = (json["tracks"]?.arrayValue ?? []).compactMap(\.objectValue)
        let known = Set(rows.compactMap { $0["row"]?.intValue })
        for case .object(var row) in excluded {
            guard let number = row["row"]?.intValue, !known.contains(number) else { continue }
            row["left_alone"] = row["reason"]
            rows.append(row)
        }
        for var row in rows.sorted(by: { ($0["row"]?.intValue ?? 0) < ($1["row"]?.intValue ?? 0) }) {
            let channel = row["channel"]?.stringValue ?? ""
            if changed.contains(channel) { first.append(.object(row)); continue }
            if blocked.contains(channel) {
                row["left_alone"] = .string(plan.steps.first { $0.channels.contains(channel) }?.reason ?? "blocked")
            } else if row["signal"] == .string("none") {
                unknown += 1
                row["left_alone"] = .string(row["disagree"] == .bool(true) ? "signs disagree" : "no sign of a kind")
            } else if row["left_alone"] == nil { row["left_alone"] = .string("already right") }
            rest.append(.object(row))
        }
        json["tracks"] = .array(changesOnly ? first : first + rest)
        json["summary"] = .object(["tracks": .int(rows.count), "changed": .int(first.count),
            "kept": .int(rest.count - unknown - blocked.count), "unclassified": .int(unknown),
            "blocked": .int(blocked.count), "new_stacks": .int(stacks), "new_buses": .int(options.summing ? stacks : 0)])
        if plan.steps.isEmpty {
            json["execution_mode"] = .string("no_changes")
            return json
        }
        var apply = params.filter { optionKeys.contains($0.key) }
        apply["digest"] = .string(plan.digest)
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
        let (original, preview) = try loadPlan(source, options: parseOptions(object))
        var plan = preview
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
    static func readback(_ plan: Plan, path: String, verified: Bool = true) -> (json: [String: Any], matches: Bool) {
        let read = (try? OfflineProjectEditor.load(URL(fileURLWithPath: path))).flatMap { try? rows($0) }
        let expected = Dictionary(grouping: plan.result, by: \.channel)
        let actual = Dictionary(grouping: read ?? [], by: \.channel)
        // A new header is allocated independently for preview and apply. Its UUID
        // must be fresh and unique. Every pre-existing object keeps its own UUID.
        let counts = Dictionary(grouping: (read ?? []).compactMap(\.uuid), by: { $0 })
        let rowCounts = Dictionary(grouping: read ?? [], by: \.rowID)
        func sameTarget(_ wanted: Row, _ got: Row) -> Bool {
            if plan.originalRows.contains(wanted.rowID) {
                guard wanted.rowID == got.rowID else { return false }
            } else {
                guard !plan.originalRows.contains(got.rowID), rowCounts[got.rowID]?.count == 1 else { return false }
            }
            guard let id = wanted.uuid, !plan.originalIDs.contains(id) else { return wanted.uuid == got.uuid }
            guard let actual = got.uuid, actual.contains(where: { $0 != 0 }) else { return false }
            return !plan.originalIDs.contains(actual) && counts[actual]?.count == 1
        }
        let continuous = read.map { rows in
            rows.count == plan.result.count && zip(plan.result, rows).allSatisfy { sameTarget($0, $1) }
        } ?? false
        func position(_ channel: String, in rows: [Row]) -> Int? {
            let indices = rows.indices.filter { rows[$0].channel == channel }
            return indices.count == 1 ? indices.first : nil
        }
        func parent(_ index: Int, in rows: [Row]) -> Int? {
            rows.indices.prefix(index).last { rows[$0].depth < rows[index].depth }
        }
        func bound(_ channel: String, _ rows: [Row]) -> Bool {
            guard var a = position(channel, in: plan.result), var b = position(channel, in: rows) else { return false }
            while true {
                let x = plan.result[a], y = rows[b]
                guard x.channel == y.channel, x.depth == y.depth, sameTarget(x, y) else { return false }
                if x.depth == 0 { return true }
                guard let p = parent(a, in: plan.result), let q = parent(b, in: rows) else { return false }
                a = p
                b = q
            }
        }
        func members(_ header: Int, in rows: [Row]) -> [Row] {
            Array(rows.dropFirst(header + 1).prefix { $0.depth > rows[header].depth })
        }
        func done(_ step: Step) -> Bool {
            guard step.reason == nil, let read else { return false }
            guard step.channels.allSatisfy({ channel in
                guard let want = expected[channel], want.count == 1,
                      let got = actual[channel], got.count == 1 else { return false }
                return want[0].uuid != nil && sameTarget(want[0], got[0])
            }) else { return false }
            switch step.kind {
            case .name:
                guard let name = step.detail["to"]?.stringValue else { return false }
                return step.channels.allSatisfy { actual[$0]?.first?.name.utf8.elementsEqual(name.utf8) == true }
            case .color: return step.channels.allSatisfy { actual[$0]?.first?.color.map { .int($0) } == step.detail["to"] }
            case .order:
                guard let target = step.channels.first,
                      let anchor = (step.detail["before"] ?? step.detail["after"])?.stringValue,
                      bound(target, read), bound(anchor, read),
                      let a = position(target, in: plan.result), let b = position(anchor, in: plan.result),
                      let x = position(target, in: read), let y = position(anchor, in: read) else { return false }
                guard (a < b) == (x < y) else { return false }
                // Later approved moves can insert siblings between this pair.
                let span = plan.result[min(a, b)...max(a, b)]
                let found = read[min(x, y)...max(x, y)]
                return span.count == found.count && zip(span, found).allSatisfy {
                    $0.channel == $1.channel && sameTarget($0, $1)
                }
            case .stack:
                guard let first = step.channels.first, let start = position(first, in: plan.result),
                      let header = parent(start, in: plan.result), let label = plan.result[header].channel,
                      bound(label, read), let found = position(label, in: read),
                      read[found].name.utf8.elementsEqual(plan.result[header].name.utf8) else { return false }
                let want = members(header, in: plan.result), got = members(found, in: read)
                return want.count == got.count && zip(want, got).allSatisfy {
                    $0.channel == $1.channel && $0.depth == $1.depth && sameTarget($0, $1)
                }
            }
        }
        let matches = continuous && read == plan.result
        let cancelled = Task.isCancelled
        let completed = matches && verified && !cancelled
        func state(_ step: Step) -> String {
            if step.reason != nil { return "not_run" }
            guard done(step) else { return "failed" }
            return completed ? "done" : "residual"
        }
        var json: [String: Any] = [
            "digest": plan.digest, "matches_plan": matches,
            "cancelled": cancelled,
            "step_status": plan.steps.map { status($0, state($0)) },
            "steps_in_file": plan.steps.filter(done).map(\.id),
            "steps_not_in_file": plan.steps.filter { !done($0) }.map { ["id": $0.id, "reason": $0.reason ?? "not read back from the file"] },
        ]
        json["result"] = read.map { $0.map { r -> [String: Any] in
            ["name": r.name, "channel": r.channel as Any? ?? NSNull(), "color": r.color as Any? ?? NSNull(), "depth": r.depth]
        } } ?? NSNull()
        return (json, completed)
    }
}
