import CryptoKit
import Foundation
import MCP

/// #1688 retains the executable portion of a session preview as one approved repair.
/// Saved instrument, patch and Session Player evidence precedes editable names.
/// An explicit override applies only to its bound track reference.
enum SessionOrganizePlanner {
    static let schema = "logic_pro_mcp_organize_plan.v1"

    enum Group: String, CaseIterable, Sendable {
        case vocals, drums, bass, guitars, keys, orchestral, synths, fx, other
    }

    /// OfflineOrganize resolves these names to saved palette indices.
    static let groupColor: [Group: String] = [
        .vocals: "red", .drums: "yellow", .bass: "purple", .guitars: "orange",
        .keys: "green", .orchestral: "cyan", .synths: "blue", .fx: "pink",
    ]

    struct Input: Sendable {
        let trackIndex: Int
        let name: String
        let type: TrackType
        let isStackHeader: Bool?
        let targetRef: String?
        var inStack = false
        var evidence: [OfflineOrganize.Evidence]? = nil
    }

    static func savedEvidence(_ data: LogicProjectData) -> [Int: [OfflineOrganize.Evidence]] {
        guard let run = try? data.arrangeRun() else { return [:] }
        let channels = Dictionary(grouping: data.channels(), by: \.label)
        let routes = Dictionary(grouping: data.routedChannels(), by: \.owner)
        let objects = Dictionary(grouping: data.trackObjects(), by: \.uuid)
        let patches = data.stripPatches(), players = data.sessionPlayerTypes()
        let instruments = OfflineOrganize.instruments(data)
        let regions = Dictionary(grouping: data.regions(), by: \.trackObject)
        var result: [Int: [OfflineOrganize.Evidence]] = [:]
        for (i, row) in data.arrangeRows(run).dropLast().enumerated() {
            guard let label = row.label, let type = OfflineOrganize.trackType(forChannel: label),
                  let matches = channels[label], matches.count == 1, let owner = matches.first?.owner,
                  let route = routes[owner], route.count == 1, let uuid = route.first?.own,
                  uuid.contains(where: { $0 != 0 }), let hits = objects[uuid], hits.count == 1,
                  hits.first?.objectID == row.objectID else { continue }
            let codes = (regions[row.objectID] ?? []).compactMap { $0.kind == .audio ? nil : players[$0.slot] }
            result[i] = OfflineOrganize.evidence(name: row.name ?? "", type: type, patch: patches[owner],
                players: codes, instrument: type == .softwareInstrument ? instruments[owner].flatMap(OfflineOrganize.instrumentName) : nil)
        }
        return result
    }

    struct Override: Sendable, Equatable {
        let targetRef: String
        let group: Group?
        let name: String?
        var color: String? = nil
        var palette: Int? = nil
    }

    /// Whole tokens for ambiguous words and substrings for distinct CJK signs. The words are track-name
    /// vocabulary in the ten UI languages and live in `AXLocalePolicy` with every other localized literal.
    static let tokenKeywords: [(Group, Set<String>)] = AXLocalePolicy.organizeTokenKeywords.compactMap { key, words in
        Group(rawValue: key).map { ($0, words) }
    }
    static let substringKeywords: [(Group, [String])] = AXLocalePolicy.organizeSubstringKeywords.compactMap { key, words in
        Group(rawValue: key).map { ($0, words) }
    }

    static let strippedExtensions: Set<String> = ["wav", "aif", "aiff", "mp3", "caf", "flac", "m4a"]

    enum Signal: String, Sendable { case trackType = "track_type", nameKeyword = "name_keyword", override, none, patch, instrument, patchName = "patch_name", player = "session_player_region" }

    struct Classification: Sendable, Equatable {
        let group: Group
        let signal: Signal
    }

    /// An exact fixed type-and-number label can identify a strip kind. The same
    /// words in a user-editable name only tell us to ignore a default track number.
    private static func numberedKind(_ label: String) -> TrackType? {
        guard let space = label.lastIndex(of: " ") else { return nil }
        let number = label[label.index(after: space)...].utf8
        guard let first = number.first, (49...57).contains(first),
              number.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let kind = String(label[..<space])
        // A padded kind ("Aux  1", " Aux 1") is not the fixed label; the label sets compare trimmed.
        guard !kind.isEmpty, kind.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(kind.utf8)
        else { return nil }
        if AXLocalePolicy.trackTypeAudio.matches(kind) { return .audio }
        if AXLocalePolicy.mixerTypeFilterInstrument.matches(kind) || AXLocalePolicy.mixerSoftwareInstrument.matches(kind) {
            return .softwareInstrument
        }
        if AXLocalePolicy.trackTypeDrummer.matches(kind) { return .drummer }
        if AXLocalePolicy.trackTypeAux.matches(kind) { return .aux }
        if AXLocalePolicy.trackTypeBus.matches(kind) { return .bus }
        if AXLocalePolicy.trackTypeMaster.matches(kind) { return .master }
        return nil
    }

    /// Fresh header reads avoid focus-moving Help. Only accept the fixed label of
    /// a uniquely associated physical strip in this same inspection. Never join
    /// the two populations by ordinal, display name or editable strip name.
    static func observedType(_ row: SessionPopulationObservation.TrackRow,
                             in report: SessionPopulationObservation.Report, savedTypes: [TrackType]? = nil) -> TrackType {
        let header = TrackType(rawValue: row.type) ?? .unknown
        guard let reference = row.trackRef, let pairs = report.associations.rows,
              let pair = pairs.first(where: { $0.trackRef == reference }),
              pairs.filter({ $0.mixerStripRef == pair.mixerStripRef }).count == 1 else { return header }
        let strips = report.strips.rows.filter { $0.mixerStripRef == pair.mixerStripRef }
        guard strips.count == 1, let strip = strips.first else { return header }
        let saved: TrackType?
        if let savedTypes, savedTypes.count == report.tracks.rows.count,
           savedTypes.indices.contains(row.trackIndex),
           report.tracks.rows.filter({ $0.name == row.name }).count == 1,
           strip.name?.utf8.elementsEqual(row.name.utf8) == true {
            saved = savedTypes[row.trackIndex]
        } else { saved = nil }
        if let label = strip.observedTypeLabel {
            guard let kind = numberedKind(label.label), header == .unknown || kind == header,
                  saved == nil || saved == .unknown || saved == kind else { return .unknown }
            return kind
        }
        guard let saved, saved != .unknown else { return header }
        return header == .unknown || header == saved ? saved : .unknown
    }

    static func classify(name: String, type: TrackType) -> Classification {
        if type == .drummer { return .init(group: .drums, signal: .trackType) }
        if numberedKind(name.trimmingCharacters(in: .whitespacesAndNewlines)) != nil {
            return .init(group: .other, signal: .none)
        }
        let lowered = name.lowercased()
        let tokens = Set(lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        // A token such as "kick2" still names a kick: compare with trailing digits removed too.
        let stems = Set(tokens.map { token -> String in
            let stem = String(token.reversed().drop(while: { $0.isNumber }).reversed())
            return stem.isEmpty ? token : stem
        }).union(tokens)
        for (group, words) in tokenKeywords {
            let phrases = substringKeywords.first { $0.0 == group }?.1 ?? []
            if !words.isDisjoint(with: stems) || phrases.contains(where: { lowered.contains($0) }) {
                return .init(group: group, signal: .nameKeyword)
            }
        }
        return .init(group: .other, signal: .none)
    }

    /// Strips an audio file extension, turns underscores into spaces and collapses whitespace.
    static func cleanName(_ name: String) -> String {
        withoutExtension(name).replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func withoutExtension(_ name: String) -> String {
        var result = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dot = result.lastIndex(of: "."),
           strippedExtensions.contains(result[result.index(after: dot)...].lowercased()),
           dot != result.startIndex {
            result = String(result[..<dot])
        }
        return result
    }

    /// What the Finder puts around the name of a copied file, which a track made from that file keeps:
    /// "Kick copy", and with a number "Kick copy 2". Read from the Finder on this Mac (key `N4_V1` of
    /// `LocalizableMerged.strings`, seen in macOS 26.3, 25D125), in the ten languages Logic has.
    static let finderCopyForms: [(open: String, close: String)] = ["en", "de", "es", "fr", "it", "ja", "ko", "pt_BR", "zh_CN", "zh_TW"].compactMap {
        let path = "/System/Library/CoreServices/Finder.app/Contents/Resources/\($0).lproj/LocalizableMerged.strings"
        guard let data = FileManager.default.contents(atPath: path),
              let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let form = table["N4_V1"] as? String else { return nil }
        return copyForm(form, name: "^=1")
    }

    /// The text before and after `name` in `template`, as a cleaned track name has it.
    private static func copyForm(_ template: String, name: String) -> (open: String, close: String)? {
        let parts = template.replacingOccurrences(of: "_", with: " ").components(separatedBy: name)
        return parts.count == 2 && parts[0] + parts[1] != "" ? (parts[0], parts[1]) : nil
    }

    private static let logicCopyForms = AXLocalePolicy.copyTemplates.compactMap { copyForm($0, name: "%@") }

    /// A cleaned name, the rules that changed it, and why a copy suffix was left on it.
    struct CleanedName: Equatable {
        var name: String
        var rules: [String] = []
        var left: String?
    }

    /// `cleanName`, then the marks of a copy. `taken` holds the other tracks' names, cleaned.
    ///
    /// Logic's own `*copied` and quoted forms cannot mean anything else and always go. A plain
    /// "copy" can belong to the name ("Hard copy"): of a repeated one only the first stays, and that
    /// one goes when a track with the bare name shows it is a copy. A bare name in use gets a number.
    static func clean(_ original: String, taken: Set<String>) -> CleanedName {
        let tidy = cleanName(original), bare = withoutExtension(original)
        var result = CleanedName(name: tidy)
        if bare != original.trimmingCharacters(in: .whitespacesAndNewlines) { result.rules.append("audio_file_extension") }
        if tidy != bare || (tidy != original && result.rules.isEmpty) { result.rules.append("underscores_and_spaces") }
        // outermost mark first
        var marks: [(with: String, without: String, certain: Bool)] = [], rest = tidy
        while let next = withoutCopyMark(rest) {
            marks.append((rest, next.name, next.certain))
            rest = next.name
        }
        guard let first = marks.last else { return result }
        var name = first.without
        if !first.certain, !taken.contains(name) {
            result.left = "\"\(first.with)\" may be the track's own name, because no track is called \"\(name)\"; overrides can change it"
            guard marks.count > 1 else { return result }
            name = first.with
        }
        result.rules.append("copy_suffix")
        result.name = name
        var number = 2
        while taken.contains(result.name) {
            result.name = "\(name) \(number)"
            number += 1
        }
        return result
    }

    /// `name` without its outermost copy mark; nil without one, or when no name would be left.
    private static func withoutCopyMark(_ name: String) -> (name: String, certain: Bool)? {
        func rest(_ s: Substring, _ certain: Bool) -> (name: String, certain: Bool)? {
            let text = cleanName(String(s))
            return text.contains { $0.isLetter || $0.isNumber } ? (text, certain) : nil
        }
        for (open, close) in logicCopyForms where !open.isEmpty && !close.isEmpty && name.hasPrefix(open) && name.hasSuffix(close) && name.count > open.count + close.count {
            return rest(name.dropFirst(open.count).dropLast(close.count), true)
        }
        // "copy 2": the number belongs to the mark.
        let digits = name.reversed().prefix { ("0"..."9").contains($0) }.count
        let unnumbered = digits == 0 ? name : name.dropLast(digits).trimmingCharacters(in: .whitespaces)
        for mark in AXLocalePolicy.copyMarks where unnumbered.hasSuffix(mark) { return rest(unnumbered.dropLast(mark.count), true) }
        for (open, close) in logicCopyForms + finderCopyForms where open.isEmpty != close.isEmpty {
            if open.isEmpty, unnumbered.hasSuffix(close) { return rest(unnumbered.dropLast(close.count), false) }
            if close.isEmpty, name.hasPrefix(open) { return rest(name.dropFirst(open.count), false) }
        }
        return nil
    }

    /// Tracks the organize never touches: Master/Output, Aux, Bus and stack headers (existing
    /// stacks are preserved). A track whose stack state is unread is excluded too.
    static func excludedReason(_ input: Input, overridden: Bool = false) -> String? {
        if input.isStackHeader == true { return "stack_header_preserved" }
        if input.inStack && !overridden { return "existing_stack_member" }
        switch input.type {
        case .master: return "master_or_output_preserved"
        case .aux, .bus: return "aux_or_bus_preserved"
        case .unknown: return "track_type_unverified"
        case .audio, .softwareInstrument, .drummer, .externalMIDI: break
        }
        guard input.isStackHeader != nil else { return "stack_state_unreadable" }
        if input.targetRef == nil { return "no_target_ref" }
        return nil
    }

    struct DuplicateNames: Error {
        let groups: [String: [String]]
        var rows: [[String: Any]] {
            groups.keys.sorted().map { ["name": $0, "tracks": groups[$0] ?? []] }
        }
    }

    static func duplicates(_ rows: [(id: String, before: String, after: String)]) -> DuplicateNames? {
        let groups = Dictionary(grouping: rows, by: \.after).filter { _, members in
            members.count > 1 && Set(members.map(\.before)).count > 1
        }
        return groups.isEmpty ? nil : DuplicateNames(groups: groups.mapValues { $0.map(\.id) })
    }

    static func savedRows(path: String, digest: String, live: [SavedTrackRail.Row])
        -> (rows: [OfflineOrganize.Row], visible: [Int])? {
        guard let data = try? OfflineProjectEditor.load(URL(fileURLWithPath: path)),
              OfflineOrganize.sha256(data.bytes) == digest, let run = try? data.arrangeRun(),
              let visible = SavedTrackRail.visibleRows(saved: SavedTrackRail.layout(data.arrangeRows(run)), live: live),
              let rows = try? OfflineOrganize.rows(data), rows.count == run.count - 1 else { return nil }
        return (rows, visible)
    }

    static func savedIdentity(_ rows: [OfflineOrganize.Row], at i: Int) -> String? {
        guard rows.indices.contains(i) else { return nil }
        let row = rows[i]
        guard row.rowID.contains(where: { $0 != 0 }), let uuid = row.uuid, uuid.contains(where: { $0 != 0 }),
              rows.filter({ $0.rowID == row.rowID || $0.uuid == uuid }).count == 1 else { return nil }
        return Data(row.rowID).base64EncodedString()
    }

    static func twinIDs(_ inputs: [Input], saved: (rows: [OfflineOrganize.Row], visible: [Int])?) -> [String: String]? {
        let twins = Dictionary(grouping: inputs.indices, by: { inputs[$0].name }).values.filter { $0.count > 1 }
        var ids: [String: String] = [:]
        for i in twins.joined() {
            guard let saved, saved.visible.indices.contains(i), let ref = inputs[i].targetRef else { return nil }
            let position = saved.visible[i]
            guard let id = savedIdentity(saved.rows, at: position),
                  saved.rows[position].name.utf8.elementsEqual(inputs[i].name.utf8) else { return nil }
            ids[ref] = id
        }
        return ids
    }

    static func plan(
        snapshotID: String, projectRef: String?, inputs: [Input], overrides: [Override],
        coverage: SessionPopulationObservation.Coverage = .complete, coverageReasons: [String] = [], cleanNames: Bool = true, exclude: Set<String> = [],
        options: OfflineOrganize.Options = .init(), hiddenNames: [Int: String] = [:]
    ) -> [String: Any] {
        let overrideByRef = Dictionary(overrides.map { ($0.targetRef, $0) }, uniquingKeysWith: { first, _ in first })
        var trackRows: [[String: Any]] = []
        var steps: [[String: Any]] = []
        var organizable: [(input: Input, group: Group)] = []
        var classifiedCount = 0
        var finalNames: [Int: String] = [:]
        var assigned = Set(overrides.compactMap(\.name)), kept: [[String: Any]] = []
        for input in inputs.sorted(by: { $0.trackIndex < $1.trackIndex }) {
            let override = input.targetRef.flatMap { overrideByRef[$0] }
            let excluded = input.targetRef.map(exclude.contains) ?? false
            if let reason = excluded ? "excluded_by_request" : excludedReason(input, overridden: override != nil) {
                trackRows.append([
                    "track_index": input.trackIndex, "track_ref": input.targetRef ?? NSNull(),
                    "name": input.name, "excluded": reason, "evidence": [] as [String],
                ])
                continue
            }
            let ref = input.targetRef!
            let cleaned = clean(input.name, taken: assigned.union(inputs.filter { $0.trackIndex != input.trackIndex }.map { cleanName($0.name) }))
            let candidate = override?.name ?? (cleanNames && !input.inStack ? cleaned.name : input.name)
            var classification = classify(name: candidate, type: input.type)
            var evidence = (input.evidence ?? []).filter { $0.signal != Signal.nameKeyword.rawValue }
            if classification.signal == .nameKeyword {
                evidence.append(.init(signal: Signal.nameKeyword.rawValue, value: candidate, group: classification.group, sure: false))
            }
            if input.type == .softwareInstrument, !evidence.contains(where: { $0.sure }) {
                classification = .init(group: .other, signal: .none)
            } else if input.type != .drummer {
                if let winner = OfflineOrganize.decide(evidence), let signal = Signal(rawValue: winner.signal) {
                    classification = .init(group: winner.group, signal: signal)
                } else { classification = .init(group: .other, signal: .none) }
            }
            if let group = override?.group { classification = .init(group: group, signal: .override) }
            if classification.signal != .none { classifiedCount += 1 }
            organizable.append((input, classification.group))
            trackRows.append([
                "track_index": input.trackIndex, "track_ref": ref, "name": input.name,
                "type": input.type.rawValue, "group": classification.group.rawValue,
                "signal": classification.signal.rawValue, "disagree": Set(evidence.map(\.group)).count > 1,
                "evidence": evidence.map { ["signal": $0.signal, "value": $0.value, "group": $0.group.rawValue, "sure": $0.sure] as [String: Any] },
            ])
            let newName = override?.name ?? (classification.signal == .none ? input.name : candidate)
            finalNames[input.trackIndex] = newName
            assigned.insert(newName)
            if cleanNames, !input.inStack, override?.name == nil, let reason = cleaned.left { kept.append(["target_ref": ref, "name": input.name, "reason": reason]) }
            if !newName.isEmpty, !newName.utf8.elementsEqual(input.name.utf8) {
                var step: [String: Any] = [
                    "kind": "rename", "target_ref": ref, "from": input.name, "to": newName,
                    "via": "logic_tracks rename {target_ref, name}",
                    "signal": override?.name != nil ? "override" : "name_cleanup",
                    "rules": override?.name != nil ? ["override"] : cleaned.rules,
                ]
                // The same check the rename writer applies, so an executable step is one it accepts.
                if TrackDispatcher.renameNameFailure(newName) == nil {
                    step["executable"] = true
                } else {
                    step["executable"] = false
                    step["reason"] = "the rename writer refuses this name (length, UTF-8 bytes or characters)"
                }
                steps.append(step)
            }
            let color: Any?
            if let label = override?.color { color = label }
            else if let index = override?.palette { color = index }
            else if input.inStack { color = nil }
            else if let index = options.groupColors[classification.group] { color = index }
            else { color = groupColor[classification.group] }
            if let color {
                steps.append([
                    "kind": "color", "target_ref": ref, "group": classification.group.rawValue,
                    "color": color, "executable": false,
                    "reason": "set_color_verified requires separate save consent and clean color evidence.",
                ])
            }
        }
        let hidden = hiddenNames.keys.sorted().compactMap { i in hiddenNames[i].map { ("saved_row_\(i)", $0, $0) } }
        if let conflict = duplicates(inputs.map {
            ($0.targetRef ?? "row_\($0.trackIndex)", $0.name, finalNames[$0.trackIndex] ?? $0.name)
        } + hidden) {
            return ["error": "invalid_params", "duplicate_names": conflict.rows, "write_attempted": false]
        }
        // Moves. Unclassified tracks and the "other" group keep their positions; classified
        // tracks fill the remaining positions in group order (stable). Each move is computed
        // against the order the previous move left, so replaying the steps in order by
        // target_ref yields the planned order. Existing groups take only names and colors.
        let order = options.groupOrder
        var moveWithheld: String?
        if coverage != .complete {
            moveWithheld = "incomplete_track_population"
        }
        let headers = Set(inputs.filter { $0.isStackHeader == true }.map(\.name))
        let existing = Set(OfflineOrganize.stackName.compactMap { headers.contains($0.value) ? $0.key : nil })
        let fixed = Set(organizable.indices.filter {
            organizable[$0].input.inStack || organizable[$0].group == .other || existing.contains(organizable[$0].group)
        })
        let movable = organizable.indices.filter { !fixed.contains($0) }
            .sorted { lhs, rhs in
                let l = order.firstIndex(of: organizable[lhs].group)!, r = order.firstIndex(of: organizable[rhs].group)!
                return l == r ? lhs < rhs : l < r
            }
        var target: [Int] = []
        var next = movable.makeIterator()
        for position in organizable.indices {
            target.append(fixed.contains(position) ? position : next.next()!)
        }
        var current = Array(organizable.indices)
        if moveWithheld == nil {
            // Fixed tracks already have the right relative order. Place each movable
            // track after its predecessor, even when that predecessor is still offset
            // by tracks that will move later. Only movable tracks become step targets.
            for (position, wanted) in target.enumerated() where !fixed.contains(wanted) {
                let from = current.firstIndex(of: wanted)!
                current.remove(at: from)
                let to = position == 0 ? 0 : current.firstIndex(of: target[position - 1])! + 1
                current.insert(wanted, at: to)
                guard from != to else { continue }
                steps.append([
                    "kind": "move", "target_ref": organizable[wanted].input.targetRef!,
                    "from_position": from, "to_position": to,
                    "group": organizable[wanted].group.rawValue, "executable": false,
                    "reason": "an open Logic offers no verified track move; positions count organizable tracks only and apply in step order; on the saved, closed project use organize_plan with path",
                ])
            }
        }
        if moveWithheld == nil {
            for group in order where group != .other && !existing.contains(group) {
                let members = organizable.filter { !$0.input.inStack && $0.group == group }.compactMap { $0.input.targetRef }
                guard members.count > 1 else { continue }
                steps.append(["kind": "stack", "stack": "folder", "group": group.rawValue,
                              "members": members, "executable": false,
                              "reason": "Live stack membership and its conditional inverse cannot be verified."])
            }
        }
        let total = organizable.count
        return [
            "schema": schema,
            "execution_mode": "dry_run_only",
            "write_attempted": false,
            "snapshot_id": snapshotID,
            "project_ref": projectRef ?? NSNull(),
            "group_colors": options.palette,
            "group_order": order.map(\.rawValue),
            "moves_withheld": moveWithheld ?? NSNull(),
            "track_coverage": coverage.rawValue,
            "track_coverage_reasons": coverageReasons,
            "planned_order": current.map { organizable[$0].input.targetRef! },
            "organizable_count": total,
            "unclassified_count": total - classifiedCount,
            "unclassified_ratio": total == 0 ? 0.0 : Double(total - classifiedCount) / Double(total),
            "tracks": trackRows,
            "steps": steps,
            "copy_suffix_kept": kept,
            "executable_step_count": steps.filter { $0["executable"] as? Bool == true }.count,
            "unmatched_overrides": overrides.map(\.targetRef)
                .filter { ref in !organizable.contains { $0.input.targetRef == ref } },
        ]
    }

    static func isColorKeep(_ step: [String: Any]) -> Bool {
        guard step["kind"] as? String == "color", let before = step["before"] as? Int else { return false }
        return before == step["after"] as? Int
    }

    /// Called only after binding saved colors and resolving native layout.
    static func preview(_ plan: inout [String: Any], changesOnly: Bool, expires: Int) {
        let rows = plan["tracks"] as? [[String: Any]] ?? []
        let steps = plan["steps"] as? [[String: Any]] ?? []
        var changed = Set<String>(), blocked = Set<String>()
        var stacks = 0, buses = 0
        for step in steps {
            if let ref = step["target_ref"] as? String {
                if step["kind"] as? String == "rename", step["executable"] as? Bool == false {
                    blocked.insert(ref)
                } else { changed.insert(ref) }
            }
            if let members = step["members"] as? [String] {
                changed.formUnion(members)
                stacks += 1
                if step["stack"] as? String == "summing" { buses += 1 }
            }
        }
        var first: [[String: Any]] = [], rest: [[String: Any]] = []
        var unknown = 0, unavailable = 0
        for var row in rows {
            let ref = row["track_ref"] as? String ?? ""
            if changed.contains(ref) { first.append(row); continue }
            if let reason = row["excluded"] as? String {
                row["left_alone"] = reason
                if ["track_type_unverified", "stack_state_unreadable", "no_target_ref"].contains(reason) { unavailable += 1 }
            } else if blocked.contains(ref) {
                unavailable += 1
                row["left_alone"] = plan["live_blocked"] as? String ?? "invalid name"
            } else if row["signal"] as? String == "none" {
                unknown += 1
                row["left_alone"] = row["disagree"] as? Bool == true ? "signs disagree" : "no sign of a kind"
            } else { row["left_alone"] = "already right" }
            rest.append(row)
        }
        plan["summary"] = ["tracks": rows.count, "changed": first.count, "kept": rest.count - unknown - unavailable,
                           "unclassified": unknown, "blocked": unavailable, "new_stacks": stacks, "new_buses": buses]
        plan["tracks"] = changesOnly ? first : first + rest
        plan["expires_in_seconds"] = expires
        if steps.isEmpty {
            plan["execution_mode"] = "no_changes"
            plan.removeValue(forKey: "apply")
        }
    }

    /// Reproduce the entire preview in a new bundle from the inspected saved
    /// version. A later save invalidates this request through the offline digest.
    static func copyCall(plan: [String: Any], path: String, digest: String, retainedColors: [[String: Any]] = []) throws -> [String: Any] {
        let bundle = URL(fileURLWithPath: path)
        let data = try OfflineProjectEditor.load(bundle)
        let rows = try OfflineOrganize.rows(data)
        guard OfflineOrganize.sha256(data.bytes) == digest,
              let tracks = plan["tracks"] as? [[String: Any]], tracks.count == rows.count,
              let steps = plan["steps"] as? [[String: Any]], let order = plan["planned_order"] as? [String]
        else { throw OfflineOrganize.failure("The saved rail changed. Inspect again.") }
        var channels: [String: String] = [:], overrides: [Value] = []
        for (row, track) in zip(rows, tracks) {
            guard let name = track["name"] as? String, row.name.utf8.elementsEqual(name.utf8),
                  let ref = track["track_ref"] as? String, channels[ref] == nil,
                  let group = track["group"] as? String, let channel = row.channel else {
                throw OfflineOrganize.failure("A saved channel is unbound.")
            }
            channels[ref] = channel
            var fields: [String: Value] = ["channel": .string(channel), "group": .string(group), "name": .string(name)]
            for step in steps + retainedColors where step["target_ref"] as? String == ref {
                if let index = step["color"] as? Int { fields["color"] = .int(index) }
                if let color = step["color"] as? String { fields["color"] = .string(color) }
                if let to = step["to"] as? String { fields["name"] = .string(to) }
            }
            overrides.append(.object(fields))
        }
        let ordered = order.compactMap { channels[$0] }
        guard ordered.count == rows.count else { throw OfflineOrganize.failure("Incomplete saved order.") }
        var options: [String: Value] = ["order": .array(ordered.map(Value.string)), "overrides": .array(overrides)]
        if let requested = plan["requested_steps"] as? [String] {
            options["steps"] = .array(requested.map(Value.string))
            if !requested.contains("order") { options["order"] = nil }
            if requested.contains("color"), let palette = plan["group_colors"] as? [String: Int] {
                options["group_colors"] = .object(palette.mapValues(Value.int))
            }
            if requested.contains("stack"), let kind = plan["stack_type"] as? String { options["stack_type"] = .string(kind) }
        }
        let preview = try OfflineOrganize.dryRun(path: path, params: options)
        guard preview["source_sha256"]?.stringValue == digest, var args = preview["apply"]?.objectValue else {
            throw OfflineOrganize.failure("The saved project changed during preview.")
        }
        let destination = bundle.deletingLastPathComponent()
            .appendingPathComponent(bundle.deletingPathExtension().lastPathComponent + "-Organized-" + UUID().uuidString + ".logicx")
        args["destination"] = .string(destination.path)
        args["confirmed"] = .bool(true)
        args["command"] = .string("offline_edit")
        let json = try encodeJSONStrict(Value.object(args), compact: true)
        guard let call = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw OfflineOrganize.failure("Could not encode the copy request.")
        }
        return call
    }

    static func namingFailure(_ plan: [String: Any]) -> String? {
        guard plan["project_ref"] is String else { return "The project is unbound. Inspect the open project again." }
        if let unmatched = plan["unmatched_overrides"] as? [String], !unmatched.isEmpty {
            return "Unbound or excluded override targets: \(unmatched)."
        }
        let changes = (plan["steps"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "rename" }
        for change in changes where change["executable"] as? Bool != true {
            return "Invalid name \(change["to"] as? String ?? "") for \(change["target_ref"] as? String ?? "unbound track")."
        }
        if changes.count > ProjectSessionAudit.maximumApprovedNames {
            return "The plan has \(changes.count) name changes. The limit is \(ProjectSessionAudit.maximumApprovedNames)."
        }
        return nil
    }

    // A native name sort is admissible only when its entire expected
    // permutation equals the preview. Otherwise try temporary folder passes.
    static func nativeLayout(steps: inout [[String: Any]], inputs: [Input], desired: [String],
                             summing: Bool, inverse: TrackSortCriterion? = nil, excluded: Set<String> = [],
                             unclassified: Set<String> = []) -> (order: [String], actions: [Value]) {
        var order = inputs.compactMap(\.targetRef)
        var actions: [Value] = []
        guard inputs.count == order.count, Set(order).count == inputs.count else { return (order, []) }
        let protected = excluded.union(inputs.filter { excludedReason($0) != nil }.compactMap(\.targetRef))
        let requested = Set(desired)
        var iterator = desired.makeIterator()
        let desired = order.map { requested.contains($0) ? (iterator.next() ?? $0) : $0 }
        var names = Dictionary(uniqueKeysWithValues: zip(order, inputs.map(\.name)))
        for row in steps where row["kind"] as? String == "rename" {
            if let ref = row["target_ref"] as? String, let name = row["to"] as? String { names[ref] = name }
        }
        if protected.isEmpty, Set(names.values).count == names.count, let inverse, desired != order, desired.count == order.count, Set(desired) == Set(order),
           zip(desired, desired.dropFirst()).allSatisfy({ names[$0]!.localizedStandardCompare(names[$1]!) == .orderedAscending }) {
            actions.append(.object(["kind": .string("sort"), "id": .string("organize_sort"),
                "criterion": .string("track_name"), "inverse_criterion": .string(inverse.rawValue), "before": .array(order.map(Value.string)),
                "after": .array(desired.map(Value.string))]))
            order = desired
            for i in steps.indices where steps[i]["kind"] as? String == "move" {
                steps[i]["executable"] = true
                steps[i]["via"] = "sort_verified"
                steps[i].removeValue(forKey: "reason")
            }
        }
        // Check each journal step separately. Undo gathers from the resulting order,
        // and cannot select an existing header or a member of an earlier stack.
        var unavailable = Set(inputs.filter { $0.isStackHeader != false || $0.inStack }.compactMap(\.targetRef))
        func reversible(_ before: [String], _ after: [String]) -> Bool {
            guard let reverse = TrackStackEngine.passes(from: after, to: before) else { return false }
            return reverse.allSatisfy { unavailable.isDisjoint(with: $0) }
        }
        func reversibleMoves(_ passes: [[String]]) -> Bool {
            var current = order
            for pass in passes {
                let next = TrackStackEngine.gathered(current, pass: pass)
                guard reversible(current, next) else { return false }
                current = next
            }
            return true
        }
        let passes = TrackStackEngine.passes(from: order, to: desired)
        let refusal: String?
        if Set(names.values).count != names.count { refusal = "move_ambiguous_names" }
        else if order.first != desired.first { refusal = "move_first_track_fixed" }
        else if let passes {
            if passes.contains(where: { !protected.isDisjoint(with: $0) }) { refusal = "move_requires_protected_track" }
            else if !reversibleMoves(passes) { refusal = "move_inverse_unavailable" }
            else { refusal = nil }
        } else { refusal = "move_order_unavailable" }
        if desired != order, let passes, refusal == nil {
            for (i, pass) in passes.enumerated() {
                let before = order
                order = TrackStackEngine.gathered(order, pass: pass)
                actions.append(.object(["kind": .string("move"), "id": .string("organize_move_\(i)"),
                    "via": .string("temporary_folder"), "tracks": .array(pass.map(Value.string)),
                    "before": .array(before.map(Value.string)), "after": .array(order.map(Value.string))]))
            }
            for i in steps.indices where steps[i]["kind"] as? String == "move" {
                steps[i]["executable"] = true
                steps[i]["via"] = "temporary_folder"
                steps[i]["passes"] = passes
                steps[i].removeValue(forKey: "reason")
            }
        }
        var grouped = Set<String>()
        for i in steps.indices where steps[i]["kind"] as? String == "stack" {
            guard let members = steps[i]["members"] as? [String], members.count > 1,
                  protected.isDisjoint(with: members), order.filter(members.contains) == members else { continue }
            let gathered = TrackStackEngine.gathered(order, pass: members)
            guard reversible(order, gathered) else {
                steps[i]["reason"] = "stack_inverse_unavailable"
                continue
            }
            grouped.formUnion(members)
            order = gathered
            unavailable.formUnion(members)
            steps[i]["executable"] = true
            steps[i].removeValue(forKey: "reason")
            let targets = Value.array(members.map(Value.string))
            var action: [String: Value] = ["kind": .string("stack"), "id": .string("organize_stack_\(i)"),
                "stack": .string(summing ? "summing" : "folder"), "members": targets,
                "parent_before": .string("root"), "parent_after": .string("organize_stack_\(i)")]
            if let raw = steps[i]["group"] as? String, let group = Group(rawValue: raw), let title = OfflineOrganize.stackName[group] {
                steps[i]["name"] = title
                action["name"] = .string(title)
            }
            if summing {
                action["new_aux"] = .object(["owner": .string("organize_stack_\(i)"),
                    "count": .int(1), "bus": .string("unused"), "sources": targets,
                    "source_outputs": .string("new_bus"), "output": .string("original_common_output")])
            }
            actions.append(.object(action))
        }
        // Gathering can itself satisfy the requested group order without a separate move.
        // A permanent folder gathers at its first member. Excluded and
        // unclassified rows can shift as a result, but must stay in their
        // original relative order and never become move targets.
        let fixed = protected.union(unclassified)
        let pending = steps.indices.filter { steps[$0]["kind"] as? String == "move" && steps[$0]["executable"] as? Bool != true }
        let covered = !grouped.isEmpty && grouped.isDisjoint(with: fixed)
            && pending.allSatisfy { (steps[$0]["target_ref"] as? String).map(grouped.contains) == true }
            && order.filter(fixed.contains) == desired.filter(fixed.contains)
            && order.filter { !fixed.contains($0) } == desired.filter { !fixed.contains($0) }
        if order == desired || covered {
            for i in pending.reversed() { steps.remove(at: i) }
        } else {
            for i in pending { steps[i]["reason"] = refusal ?? "move_order_unavailable" }
        }
        return (order, actions)
    }

    /// Bind every requested save and its expected palette index into the approval digest.
    static func includingColors(_ colors: [Value], layout: [Value] = [], twinIDs: [String: String] = [:], in json: String) throws -> ProjectSessionAudit.CanonicalRepairPlan {
        guard var body = try JSONDecoder().decode(Value.self, from: Data(json.utf8)).objectValue,
              body["executable"] == .bool(true), let names = body["steps"]?.arrayValue,
              names.allSatisfy({ $0.objectValue?["kind"] == .string("name") }),
              !colors.isEmpty || !layout.isEmpty else { throw OfflineOrganize.failure("Missing executable naming footprint") }
        let keeps = colors.filter { $0.objectValue?["before"] == $0.objectValue?["after"] }
        if !keeps.isEmpty { body["color_keeps"] = .array(keeps) }
        let changes = colors.filter { !keeps.contains($0) }
        let batch: [Value] = changes.isEmpty ? [] : [.object(["kind": .string("color"), "id": .string("color_batch"),
            "colors": .array(changes), "save": .bool(true)])]
        body["steps"] = .array(batch + names + layout)
        let inventory = layout.compactMap { $0.objectValue?["new_aux"] }
        if !inventory.isEmpty { body["new_object_inventory"] = .array(inventory) }
        body["preview"] = body["steps"]
        if !twinIDs.isEmpty {
            body["layout_row_ids"] = .object(twinIDs.mapValues(Value.string))
        }
        if !colors.isEmpty || !twinIDs.isEmpty {
            body["save"] = .bool(true)
            body["save_scope"] = .string("Save the changed colors together and save any later name or layout changes for verification. Undo may save restored names and other pending edits before restoring colors.")
        }
        if !twinIDs.isEmpty {
            body["save_scope"] = .string((colors.isEmpty ? "" : (body["save_scope"]?.stringValue ?? "") + " ")
                + "Save the layout to verify tracks with identical names by saved row UUID.")
        }
        body.removeValue(forKey: "plan_id")
        body.removeValue(forKey: "digest")
        let encoded = try encodeJSONStrict(Value.object(body), compact: true)
        let digest = SHA256.hash(data: Data(encoded.utf8)).map { String(format: "%02x", $0) }.joined()
        let id = (colors.isEmpty && twinIDs.isEmpty ? "plan_layout_" : "plan_save_") + UUID().uuidString
        body["plan_id"] = .string(id)
        body["digest"] = .string(digest)
        return .init(id: id, digest: digest, json: try encodeJSONStrict(Value.object(body), compact: true))
    }

    static func namingIntent(_ plan: [String: Any]) -> [String: Value]? {
        guard let snapshot = plan["snapshot_id"] as? String, let project = plan["project_ref"] as? String,
              let unmatched = plan["unmatched_overrides"] as? [String], unmatched.isEmpty,
              let steps = plan["steps"] as? [[String: Any]] else { return nil }
        var targets: [Value] = [], names: [Value] = []
        for step in steps where step["kind"] as? String == "rename" {
            guard step["executable"] as? Bool == true, let ref = step["target_ref"] as? String,
                  let name = step["to"] as? String else { return nil }
            let handle = Value.string("track_\(targets.count)")
            targets.append(.object(["handle": handle, "track_ref": .string(ref)]))
            names.append(.object(["target": handle, "name": .string(name)]))
        }
        guard !names.isEmpty, names.count <= ProjectSessionAudit.maximumApprovedNames else { return nil }
        return ["snapshot_id": .string(snapshot), "names": .array(names),
                "policy": .object(["schema": .string(ProjectSessionAudit.intentPolicySchema),
                                   "project_ref": .string(project), "targets": .array(targets)])]
    }

    /// Parses `overrides: [{target_ref, group?, name?, color?}]`. Returns nil on any malformed entry.
    static func parseOverrides(_ value: Value?) -> [Override]? {
        guard let value else { return [] }
        guard case .array(let entries) = value, entries.count <= 256 else { return nil }
        var result: [Override] = []
        for entry in entries {
            guard case .object(let object) = entry,
                  Set(object.keys).isSubset(of: ["target_ref", "group", "name", "color"]),
                  case .string(let ref)? = object["target_ref"], ref.hasPrefix("trk_") else { return nil }
            var group: Group?
            if let raw = object["group"] {
                guard case .string(let text) = raw, let parsed = Group(rawValue: text) else { return nil }
                group = parsed
            }
            var name: String?
            if let raw = object["name"] {
                guard case .string(let text) = raw, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                name = text
            }
            var color: String?
            var palette: Int?
            if let raw = object["color"] {
                guard let index = OfflineOrganize.paletteNumber(raw) else { return nil }
                if case .string(let text) = raw { color = text } else { palette = index }
            }
            guard group != nil || name != nil || color != nil || palette != nil, !result.contains(where: { $0.targetRef == ref }) else { return nil }
            result.append(.init(targetRef: ref, group: group, name: name, color: color, palette: palette))
        }
        return result
    }
}
