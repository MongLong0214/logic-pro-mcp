import Foundation
import MCP

/// #1688: the dry run of a one-call session organize (sort, name, color).
///
/// It reads a retained `inspect_session` capture and returns the exact plan: each rename, color
/// and move with the `target_ref` it would act on. It writes nothing. Steps carry `executable`:
/// rename runs through `logic_tracks rename` with that `target_ref`; color and move have no
/// verified write in this build (`track.set_color` is not exposed, #1686; there is no arbitrary
/// track move), so they are planned but marked not executable with the reason.
///
/// Classification uses the track type first (locale-independent), then name keywords in the ten
/// UI languages, then explicit overrides bound by `target_ref`. A default name such as "Audio 14"
/// matches no keyword and stays unclassified; the plan reports the unclassified ratio.
enum SessionOrganizePlanner {
    static let schema = "logic_pro_mcp_organize_plan.v1"

    enum Group: String, CaseIterable, Sendable {
        case vocals, drums, bass, guitars, keys, orchestral, synths, fx, other
    }

    /// Group color as a semantic name. Not a Logic palette index: no track color can be written
    /// or read back on Logic 13 (#1686). Logic's own color command, which this plan does not drive:
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Assign%20Track%20Color%E2%80%A6#value
    /// canonical: "Assign Track Color…"
    static let groupColor: [Group: String] = [
        .vocals: "red", .drums: "yellow", .bass: "purple", .guitars: "orange",
        .keys: "green", .orchestral: "brown", .synths: "blue", .fx: "gray",
    ]

    struct Input: Sendable {
        let trackIndex: Int
        let name: String
        let type: TrackType
        let isStackHeader: Bool?
        let targetRef: String?
        var observedDepth: Int? = nil
    }

    struct Override: Sendable, Equatable {
        let targetRef: String
        let group: Group?
        let name: String?
        var color: String? = nil
    }

    /// Whole-token keywords for Latin-script names, substrings for CJK names.
    /// Omit "lead" and "chorus": a role or section can accompany any instrument,
    /// including a name matched later by the CJK substring table.
    static let tokenKeywords: [(Group, Set<String>)] = [
        (.vocals, ["vocal", "vocals", "vox", "voice", "bgv", "choir", "gesang", "stimme", "voz", "voix",
                   "chant", "voce", "coro"]),
        (.drums, ["drum", "drums", "kick", "snare", "hihat", "hh", "tom", "toms", "overhead", "overheads",
                  "perc", "percussion", "cymbal", "ride", "clap", "schlagzeug", "bateria", "batería",
                  "batterie", "batteria", "caja"]),
        (.orchestral, ["strings", "string", "violin", "violins", "viola", "cello", "contrabass", "brass",
                       "horn", "horns", "trumpet", "trombone", "flute", "oboe", "clarinet", "bassoon",
                       "streicher", "cuerdas", "cordes", "archi", "cordas", "violine", "violon",
                       "violino", "violín", "violoncelle", "klarinette", "bassklarinette", "clarinette",
                       "clarinete", "clarinetto"]),
        (.bass, ["bass", "sub", "808", "bajo", "basse", "basso", "baixo"]),
        (.guitars, ["guitar", "guitars", "gtr", "gitarre", "guitarra", "guitare", "chitarra"]),
        (.keys, ["piano", "keys", "rhodes", "organ", "epiano", "wurli", "klavier", "orgel", "órgano",
                 "organo", "orgue", "órgão", "teclado", "clavier", "pianoforte"]),
        (.synths, ["synth", "synths", "pad", "pads", "arp", "pluck", "sintetizador",
                   "synthé", "sintetizzatore"]),
        (.fx, ["fx", "sfx", "riser", "impact", "sweep", "noise", "efecto", "effet", "effetto",
               "efeito", "effekt"]),
    ]
    static let substringKeywords: [(Group, [String])] = [
        (.vocals, ["ボーカル", "보컬", "人声", "人聲"]),
        (.drums, ["ドラム", "드럼", "鼓"]),
        (.orchestral, ["스트링", "弦乐", "弦樂", "バイオリン", "바이올린",
                       "小提琴", "中提琴", "大提琴", "低音提琴"]),
        (.bass, ["ベース", "베이스", "贝斯", "貝斯"]),
        (.guitars, ["ギター", "기타", "吉他"]),
        (.keys, ["ピアノ", "피아노", "钢琴", "鋼琴", "オルガン", "오르간", "风琴", "風琴"]),
        (.synths, ["シンセ", "신스", "合成器"]),
        (.fx, ["効果音", "音效"]),
    ]

    static let strippedExtensions: Set<String> = ["wav", "aif", "aiff", "mp3", "caf", "flac", "m4a"]

    enum Signal: String, Sendable { case trackType = "track_type", nameKeyword = "name_keyword", override, none }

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
                             in report: SessionPopulationObservation.Report) -> TrackType {
        let header = TrackType(rawValue: row.type) ?? .unknown
        guard let reference = row.trackRef, let pairs = report.associations.rows,
              let pair = pairs.first(where: { $0.trackRef == reference }),
              pairs.filter({ $0.mixerStripRef == pair.mixerStripRef }).count == 1 else { return header }
        let strips = report.strips.rows.filter { $0.mixerStripRef == pair.mixerStripRef }
        guard strips.count == 1, let label = strips.first?.observedTypeLabel else { return header }
        guard let kind = numberedKind(label.label), header == .unknown || kind == header else { return .unknown }
        return kind
    }

    static func classify(name: String, type: TrackType) -> Classification {
        if type == .drummer { return .init(group: .drums, signal: .trackType) }
        // Use the same stem before and after cleanup. In an imported default
        // name such as Audio_808.wav the number is a track ordinal.
        let cleaned = cleanName(name)
        // A take number or instrument can follow the default label. Remove
        // only the leading label so a later independent "808" still counts.
        var evidence = cleaned[...]
        if let digit = cleaned.firstIndex(where: { $0.isNumber }) {
            let end = cleaned[digit...].prefix(while: { $0.isNumber }).endIndex
            if (end == cleaned.endIndex || !cleaned[end].isLetter),
               numberedKind(String(cleaned[..<end])) != nil {
                evidence = cleaned[end...]
            }
        }
        let lowered = evidence.lowercased()
        // Latin keywords can touch a CJK name without a space. Keep the original
        // indices so a script boundary cannot join two words into a compound.
        let tokens = lowered.matches(of: #/[\p{Latin}\p{N}]+/#).map(\.output)
        // A token such as "kick2" still names a kick: compare with trailing digits removed too.
        let wordsInOrder = tokens.map { token -> String in
            let stem = String(token.reversed().drop(while: { $0.isNumber }).reversed())
            return stem.isEmpty ? String(token) : stem
        }
        // Consume only the words in a compound name. A separate occurrence
        // of the same word can still contradict it, as in "Double Bass Bass".
        var matches = Set<Group>()
        var compoundWords = Set<Int>()
        for i in tokens.indices.dropLast() {
            let first = tokens[i], second = wordsInOrder[i + 1]
            let separator = lowered[first.endIndex..<tokens[i + 1].startIndex]
            guard !separator.contains(where: \.isLetter) else { continue }
            // Keep the existing hyphenated French drum names. A separator
            // such as "/" between bass and guitar can list two instruments.
            if (wordsInOrder[i] == "grosse" && second == "caisse") || (wordsInOrder[i] == "caisse" && second == "claire") {
                matches.insert(.drums)
                continue
            }
            guard separator == " " else { continue }
            switch (first, second) {
            case ("double", "bass"), ("bass", "clarinet"), ("clarinette", "basse"),
                 ("clarinete", "bajo"), ("clarinetto", "basso"), ("clarinete", "baixo"):
                matches.insert(.orchestral)
            case ("bass", "drum"): matches.insert(.drums)
            case ("bass", "guitar"): matches.insert(.bass)
            default: continue
            }
            compoundWords.insert(i)
            compoundWords.insert(i + 1)
        }
        var stems = Set<String>()
        for i in tokens.indices where !compoundWords.contains(i) {
            stems.insert(String(tokens[i]))
            stems.insert(wordsInOrder[i])
        }
        for (group, words) in tokenKeywords where !words.isDisjoint(with: stems) {
            matches.insert(group)
        }
        for (group, words) in substringKeywords where words.contains(where: { lowered.contains($0) }) {
            matches.insert(group)
        }
        // A low register alone does not establish an instrument. A guitar
        // or bass keyword alongside it can also describe a different part.
        if lowered.contains("低音"), matches.contains(.guitars) || matches.contains(.bass) {
            return .init(group: .other, signal: .none)
        }
        guard matches.count == 1, let group = matches.first else {
            return .init(group: .other, signal: .none)
        }
        return .init(group: group, signal: .nameKeyword)
    }

    /// Normalize separators before stripping audio extensions so reinspection
    /// cannot reveal another rename for the same imported stem.
    static func cleanName(_ name: String) -> String {
        let normalized = name.split(whereSeparator: { $0 == "_" || $0.isWhitespace }).joined(separator: " ")
        var stem = normalized[...]
        while let dot = stem.lastIndex(of: "."), dot != stem.startIndex,
              strippedExtensions.contains(stem[stem.index(after: dot)...].lowercased()) {
            stem = stem[..<dot]
            if stem.last == " " { stem.removeLast() }
        }
        return String(stem)
    }

    /// Tracks the organize never touches: Master/Output, Aux, Bus and stack headers (existing
    /// stacks are preserved). A track whose stack state is unread is excluded too.
    static func excludedReason(_ input: Input) -> String? {
        switch input.type {
        case .master: return "master_or_output_preserved"
        case .aux, .bus: return "aux_or_bus_preserved"
        case .unknown: return "track_type_unverified"
        case .audio, .softwareInstrument, .drummer, .externalMIDI: break
        }
        guard let stack = input.isStackHeader else { return "stack_state_unreadable" }
        if stack { return "stack_header_preserved" }
        if input.targetRef == nil { return "no_target_ref" }
        return nil
    }

    static func plan(
        snapshotID: String, projectRef: String?, inputs: [Input], overrides: [Override],
        includeRenames: Bool = true, includeColors: Bool = true, stackKind: TrackStackKind? = nil,
        associationsComplete: Bool = true,
        coverage: SessionPopulationObservation.Coverage = .complete, coverageReasons: [String] = []
    ) -> [String: Any] {
        let overrideByRef = Dictionary(overrides.map { ($0.targetRef, $0) }, uniquingKeysWith: { first, _ in first })
        var trackRows: [[String: Any]] = []
        var steps: [[String: Any]] = []
        var organizable: [(input: Input, group: Group)] = []
        var classifiedCount = 0
        // A non-header can still be a child. Once a possible stack begins,
        // only an observed root ends the uncertain span. Never infer its end
        // from a name, strip type, or another non-header.
        var possibleParent = false
        for input in inputs.sorted(by: { $0.trackIndex < $1.trackIndex }) {
            if input.observedDepth == 0 { possibleParent = false }
            let membershipReason: String?
            if let depth = input.observedDepth, depth > 0 {
                membershipReason = "stack_member_preserved"
            } else {
                membershipReason = possibleParent ? "stack_membership_unverified" : nil
            }
            if input.isStackHeader != false || membershipReason != nil { possibleParent = true }
            if let reason = excludedReason(input) ?? membershipReason {
                trackRows.append([
                    "track_index": input.trackIndex, "track_ref": input.targetRef ?? NSNull(),
                    "name": input.name, "excluded": reason,
                ])
                continue
            }
            let ref = input.targetRef!
            let override = overrideByRef[ref]
            var classification = classify(name: input.name, type: input.type)
            if let group = override?.group { classification = .init(group: group, signal: .override) }
            if classification.signal != .none { classifiedCount += 1 }
            organizable.append((input, classification.group))
            trackRows.append([
                "track_index": input.trackIndex, "track_ref": ref, "name": input.name,
                "type": input.type.rawValue, "group": classification.group.rawValue,
                "signal": classification.signal.rawValue,
            ])
            let newName = override?.name ?? cleanName(input.name)
            if includeRenames, !newName.isEmpty, !newName.utf8.elementsEqual(input.name.utf8) {
                var step: [String: Any] = [
                    "kind": "rename", "target_ref": ref, "from": input.name, "to": newName,
                    "via": "logic_tracks rename {target_ref, name}",
                    "signal": override?.name != nil ? "override" : "name_cleanup",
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
            if includeColors, let color = override?.color ?? groupColor[classification.group] {
                steps.append([
                    "kind": "color", "target_ref": ref, "group": classification.group.rawValue,
                    "color": color, "executable": false,
                    "signal": override?.color == nil ? "group_color" : "override",
                    "reason": "track.set_color is not exposed: Logic 13 offers no verifiable color write or readback (#1686)",
                ])
            }
        }
        // Moves. Unclassified tracks and the "other" group keep their positions; classified
        // tracks fill the remaining positions in group order (stable). Each move is computed
        // against the order the previous move left, so replaying the steps in order by
        // target_ref yields the planned order. A session with a stack header or a row whose
        // stack state is unread gets no moves: stack membership cannot be shown preserved.
        let order = Group.allCases
        var orderWithheld: String?
        if coverage != .complete {
            orderWithheld = "incomplete_track_population"
        } else if inputs.contains(where: { $0.isStackHeader != false }) {
            orderWithheld = "stack_present_or_unread: moves are withheld so existing stack membership is preserved"
        } else if !associationsComplete {
            // A full header count can still omit a Mixer pair. Both moves and
            // stacks would then use positions from a truncated list of targets.
            orderWithheld = "incomplete_track_associations"
        }
        let fixed = Set(organizable.indices.filter { organizable[$0].group == .other })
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
        if orderWithheld == nil {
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
                    "reason": "no verified arbitrary track move exists; positions count organizable tracks only and apply in step order",
                ])
            }
        }
        // After the proposed moves, current maps destination slots to source tracks.
        // A protected slot or an unclassified track breaks a run. Never bridge it
        // by gathering all tracks with the same group into a single selection.
        if let stackKind, orderWithheld == nil {
            var start = 0
            while start < current.count {
                let group = organizable[current[start]].group
                var end = start + 1
                while end < current.count,
                      organizable[current[end]].group == group,
                      organizable[end].input.trackIndex == organizable[end - 1].input.trackIndex + 1 {
                    end += 1
                }
                if group != .other, end - start >= 2 {
                    let members = current[start..<end].map { organizable[$0].input.targetRef! }
                    steps.append([
                        "kind": "stack", "stack_kind": stackKind.rawValue, "group": group.rawValue,
                        "member_refs": members, "executable": false,
                        "reason": "stack creation is not part of the confirmed rename plan",
                    ])
                }
                start = end
            }
        }
        let total = organizable.count
        var plan: [String: Any] = [
            "schema": schema,
            "execution_mode": "dry_run_only",
            "write_attempted": false,
            "snapshot_id": snapshotID,
            "project_ref": projectRef ?? NSNull(),
            "group_order": order.map(\.rawValue),
            "moves_withheld": orderWithheld ?? NSNull(),
            "track_coverage": coverage.rawValue,
            "track_coverage_reasons": coverageReasons,
            "planned_order": current.map { organizable[$0].input.targetRef! },
            "organizable_count": total,
            "unclassified_count": total - classifiedCount,
            "unclassified_ratio": total == 0 ? 0.0 : Double(total - classifiedCount) / Double(total),
            "tracks": trackRows,
            "steps": steps,
            "executable_step_count": steps.filter { $0["executable"] as? Bool == true }.count,
            "unmatched_overrides": overrides.map(\.targetRef)
                .filter { ref in !organizable.contains { $0.input.targetRef == ref } },
        ]
        if let stackKind {
            plan["stack_kind"] = stackKind.rawValue
            plan["stacks_withheld"] = orderWithheld ?? NSNull()
        }
        return plan
    }

    /// Only the server-generated preview contributes changes. Reuse the repair parser's
    /// bounds and target checks. Padded handles keep canonical name order in track order.
    static func renameIntent(_ plan: [String: Any], projectRef: String)
        -> (policy: ProjectSessionAudit.IntentPolicy, value: Value, names: [ProjectSessionAudit.ApprovedName])? {
        guard let unmatched = plan["unmatched_overrides"] as? [String], unmatched.isEmpty,
              let steps = plan["steps"] as? [[String: Any]] else { return nil }
        var targets: [Value] = [], names: [Value] = []
        for step in steps where step["kind"] as? String == "rename" {
            guard step["executable"] as? Bool == true,
                  let ref = step["target_ref"] as? String, let name = step["to"] as? String else { return nil }
            let handle = Value.string(String(format: "track_%03d", targets.count))
            targets.append(.object(["handle": handle, "track_ref": .string(ref)]))
            names.append(.object(["target": handle, "name": .string(name)]))
        }
        let object: [String: Value] = [
            "schema": .string(ProjectSessionAudit.intentPolicySchema), "project_ref": .string(projectRef),
            "targets": .array(targets), "roles": .array([]), "outputs": .array([])
        ]
        guard !names.isEmpty, case .accepted(let policy) = ProjectSessionAudit.parseIntentPolicy(object),
              let approved = ProjectSessionAudit.parseApprovedNames(.array(names), policy: policy) else { return nil }
        return (policy, .object(object), approved)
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
            if let raw = object["color"] {
                guard case .string(let text) = raw, groupColor.values.contains(text) else { return nil }
                color = text
            }
            guard group != nil || name != nil || color != nil,
                  !result.contains(where: { $0.targetRef == ref }) else { return nil }
            result.append(.init(targetRef: ref, group: group, name: name, color: color))
        }
        return result
    }
}
