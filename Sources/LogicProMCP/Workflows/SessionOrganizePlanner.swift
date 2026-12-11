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
    /// or read back on Logic 13 (#1686).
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
    }

    struct Override: Sendable, Equatable {
        let targetRef: String
        let group: Group?
        let name: String?
    }

    /// Whole-token keywords for Latin-script names, substrings for CJK names.
    static let tokenKeywords: [(Group, Set<String>)] = [
        (.vocals, ["vocal", "vocals", "vox", "voice", "bgv", "choir", "gesang", "stimme", "voz", "voix",
                   "chant", "voce", "coro", "chorus"]),
        (.drums, ["drum", "drums", "kick", "snare", "hihat", "hh", "tom", "toms", "overhead", "overheads",
                  "perc", "percussion", "cymbal", "ride", "clap", "schlagzeug", "bateria", "batería",
                  "batterie", "batteria", "caja", "grosse"]),
        (.orchestral, ["strings", "string", "violin", "violins", "viola", "cello", "contrabass", "brass",
                       "horn", "horns", "trumpet", "trombone", "flute", "oboe", "clarinet", "bassoon",
                       "streicher", "cuerdas", "cordes", "archi", "cordas", "violine", "violon",
                       "violino", "violín", "violoncelle"]),
        (.bass, ["bass", "sub", "808", "bajo", "basse", "basso", "baixo"]),
        (.guitars, ["guitar", "guitars", "gtr", "gitarre", "guitarra", "guitare", "chitarra"]),
        (.keys, ["piano", "keys", "rhodes", "organ", "epiano", "wurli", "klavier", "orgel", "órgano",
                 "organo", "orgue", "órgão", "teclado", "clavier", "pianoforte"]),
        (.synths, ["synth", "synths", "pad", "pads", "lead", "arp", "pluck", "sintetizador",
                   "synthé", "sintetizzatore"]),
        (.fx, ["fx", "sfx", "riser", "impact", "sweep", "noise", "efecto", "effet", "effetto",
               "efeito", "effekt"]),
    ]
    static let substringKeywords: [(Group, [String])] = [
        (.vocals, ["ボーカル", "보컬", "人声", "人聲"]),
        (.drums, ["ドラム", "드럼", "鼓"]),
        (.orchestral, ["스트링", "弦乐", "弦樂", "バイオリン", "바이올린", "小提琴"]),
        (.bass, ["ベース", "베이스", "贝斯", "貝斯", "低音"]),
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

    static func classify(name: String, type: TrackType) -> Classification {
        if type == .drummer { return .init(group: .drums, signal: .trackType) }
        let lowered = name.lowercased()
        let tokens = Set(lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        // A token such as "kick2" still names a kick: compare with trailing digits removed too.
        let stems = Set(tokens.map { token -> String in
            let stem = String(token.reversed().drop(while: { $0.isNumber }).reversed())
            return stem.isEmpty ? token : stem
        }).union(tokens)
        for (group, words) in tokenKeywords where !words.isDisjoint(with: stems) {
            return .init(group: group, signal: .nameKeyword)
        }
        for (group, words) in substringKeywords where words.contains(where: { lowered.contains($0) }) {
            return .init(group: group, signal: .nameKeyword)
        }
        return .init(group: .other, signal: .none)
    }

    /// Strips an audio file extension, turns underscores into spaces and collapses whitespace.
    static func cleanName(_ name: String) -> String {
        var result = name
        if let dot = result.lastIndex(of: "."),
           strippedExtensions.contains(result[result.index(after: dot)...].lowercased()),
           dot != result.startIndex {
            result = String(result[..<dot])
        }
        result = result.replacingOccurrences(of: "_", with: " ")
        return result.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Tracks the organize never touches: Master/Output, Aux, Bus and stack headers (existing
    /// stacks are preserved). A track whose stack state is unread is excluded too.
    static func excludedReason(_ input: Input) -> String? {
        switch input.type {
        case .master: return "master_or_output_preserved"
        case .aux, .bus: return "aux_or_bus_preserved"
        default: break
        }
        if input.isStackHeader == true { return "stack_header_preserved" }
        if input.targetRef == nil { return "no_target_ref" }
        return nil
    }

    static func plan(
        snapshotID: String, projectRef: String?, inputs: [Input], overrides: [Override]
    ) -> [String: Any] {
        let overrideByRef = Dictionary(overrides.map { ($0.targetRef, $0) }, uniquingKeysWith: { first, _ in first })
        var trackRows: [[String: Any]] = []
        var steps: [[String: Any]] = []
        var organizable: [(input: Input, group: Group)] = []
        var classifiedCount = 0
        for input in inputs.sorted(by: { $0.trackIndex < $1.trackIndex }) {
            if let reason = excludedReason(input) {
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
            if !newName.isEmpty, newName != input.name {
                steps.append([
                    "kind": "rename", "target_ref": ref, "from": input.name, "to": newName,
                    "executable": true, "via": "logic_tracks rename {target_ref, name}",
                    "signal": override?.name != nil ? "override" : "name_cleanup",
                ])
            }
            if let color = groupColor[classification.group] {
                steps.append([
                    "kind": "color", "target_ref": ref, "group": classification.group.rawValue,
                    "color": color, "executable": false,
                    "reason": "track.set_color is not exposed: Logic 13 offers no verifiable color write or readback (#1686)",
                ])
            }
        }
        // Stable sort by group order. "other" goes last and keeps its relative order.
        let order = Group.allCases
        let sorted = organizable.enumerated().sorted { lhs, rhs in
            let l = order.firstIndex(of: lhs.element.group)!, r = order.firstIndex(of: rhs.element.group)!
            return l == r ? lhs.offset < rhs.offset : l < r
        }
        for (to, entry) in sorted.enumerated() where entry.offset != to {
            steps.append([
                "kind": "move", "target_ref": entry.element.input.targetRef!,
                "from_position": entry.offset, "to_position": to,
                "group": entry.element.group.rawValue, "executable": false,
                "reason": "no verified arbitrary track move exists; positions count organizable tracks only",
            ])
        }
        let total = organizable.count
        return [
            "schema": schema,
            "execution_mode": "dry_run_only",
            "write_attempted": false,
            "snapshot_id": snapshotID,
            "project_ref": projectRef ?? NSNull(),
            "group_order": order.map(\.rawValue),
            "organizable_count": total,
            "unclassified_count": total - classifiedCount,
            "unclassified_ratio": total == 0 ? 0.0 : Double(total - classifiedCount) / Double(total),
            "tracks": trackRows,
            "steps": steps,
            "executable_step_count": steps.filter { $0["executable"] as? Bool == true }.count,
            "unmatched_overrides": overrides.map(\.targetRef)
                .filter { ref in !organizable.contains { $0.input.targetRef == ref } },
        ]
    }

    /// Parses `overrides: [{target_ref, group?, name?}]`. Returns nil on any malformed entry.
    static func parseOverrides(_ value: Value?) -> [Override]? {
        guard let value else { return [] }
        guard case .array(let entries) = value, entries.count <= 256 else { return nil }
        var result: [Override] = []
        for entry in entries {
            guard case .object(let object) = entry,
                  Set(object.keys).isSubset(of: ["target_ref", "group", "name"]),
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
            guard group != nil || name != nil, !result.contains(where: { $0.targetRef == ref }) else { return nil }
            result.append(.init(targetRef: ref, group: group, name: name))
        }
        return result
    }
}
