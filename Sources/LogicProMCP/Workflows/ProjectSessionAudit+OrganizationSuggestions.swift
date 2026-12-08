import Foundation

extension ProjectSessionAudit {
    /// Advisory interpretation of the names in one inspection. This adds no plan, native
    /// observation, rename, color, ordering or stack action. Acceptance still belongs to the
    /// existing intent-policy caller, and all emitted role members are unaccepted candidates.
    struct OrganizationSuggestions: Codable, Equatable, Sendable {
        let schema: String
        let snapshotID: String
        let readOnly: Bool
        let source: String
        let scope: String
        let coverage: String
        let sourceReasons: [String]
        let examinedRows: Int
        let omittedRows: Int
        let truncated: Bool
        let rows: [OrganizationSuggestionRow]
        let targets: [OrganizationSuggestionTarget]
        let roles: [OrganizationSuggestionRole]

        enum CodingKeys: String, CodingKey {
            case schema, source, scope, coverage, truncated, rows, targets, roles
            case snapshotID = "snapshot_id"
            case readOnly = "read_only"
            case sourceReasons = "source_reasons"
            case examinedRows = "examined_rows"
            case omittedRows = "omitted_rows"
        }
    }

    struct OrganizationSuggestionRow: Codable, Equatable, Sendable {
        let row: Int
        let trackRef: String?
        let name: String
        let role: String?
        let matchedRoles: [String]
        let matchedCues: [String]
        let confidence: String
        let reason: String
        let accepted: Bool

        enum CodingKeys: String, CodingKey {
            case row, name, role, confidence, reason, accepted
            case trackRef = "track_ref"
            case matchedRoles = "matched_roles"
            case matchedCues = "matched_cues"
        }
    }

    /// Encoding views of the existing policy components, not a second intent-policy schema.
    struct OrganizationSuggestionTarget: Codable, Equatable, Sendable {
        let handle: String
        let trackRef: String

        init(_ target: IntentTarget) {
            handle = target.handle
            trackRef = target.trackRef.rawValue
        }

        enum CodingKeys: String, CodingKey {
            case handle
            case trackRef = "track_ref"
        }
    }

    struct OrganizationSuggestionRole: Codable, Equatable, Sendable {
        struct Member: Codable, Equatable, Sendable {
            let handle: String
            let accepted: Bool
        }

        let role: String
        let members: [Member]

        init(_ candidate: IntentRole) {
            role = candidate.role
            members = candidate.members.map { Member(handle: $0.handle, accepted: $0.accepted) }
        }
    }

    // Bound the advisory response to 128 rows. This is an output-size limit, independent of any
    // mutation or repair-plan limit, and says nothing about execution capacity or speed.
    static let organizationSuggestionRowLimit = 128

    static func organizationSuggestions(
        report: SessionPopulationObservation.Report
    ) -> OrganizationSuggestions {
        organizationSuggestions(snapshotID: report.snapshotId, scope: report.scope, tracks: report.tracks)
    }

    /// Pure seam shared by the report adapter and focused tests. It never reads the cache,
    /// consults a provider, creates a reference, or upgrades the input population coverage.
    static func organizationSuggestions(
        snapshotID: String,
        scope: SessionPopulationObservation.Scope,
        tracks: SessionPopulationObservation.TracksSection
    ) -> OrganizationSuggestions {
        let referenceCounts = tracks.rows.reduce(into: [String: Int]()) { counts, row in
            if let reference = row.trackRef { counts[reference, default: 0] += 1 }
        }
        let nameCounts = tracks.rows.reduce(into: [String: Int]()) { counts, row in
            counts[organizationNameKey(row.name), default: 0] += 1
        }
        let sourceUnavailable = tracks.coverage == .unavailable || tracks.coverage == .unstable
            || tracks.reasons.contains(where: organizationSourceReasonPreventsSuggestion)

        var rows: [OrganizationSuggestionRow] = []
        var targets: [IntentTarget] = []
        var membersByRole: [String: [IntentRoleMember]] = [:]
        for (ordinal, row) in tracks.rows.prefix(organizationSuggestionRowLimit).enumerated() {
            let unavailable: String?
            if sourceUnavailable {
                unavailable = "source_unavailable_or_stale"
            } else if row.placeholder == true {
                unavailable = "placeholder_track"
            } else if row.isStackHeader == true {
                unavailable = "stack_header"
            } else if row.isStackHeader == nil {
                unavailable = "stack_state_unobserved"
            } else if let reference = row.trackRef, organizationReferenceIsUsable(reference) {
                unavailable = referenceCounts[reference] == 1 ? nil : "duplicate_track_reference"
            } else {
                unavailable = "track_reference_unavailable"
            }
            if let unavailable {
                rows.append(.init(row: row.row, trackRef: row.trackRef, name: row.name, role: nil,
                    matchedRoles: [], matchedCues: [], confidence: "unavailable", reason: unavailable,
                    accepted: false))
                continue
            }
            let nameKey = organizationNameKey(row.name)
            if nameCounts[nameKey, default: 0] > 1 {
                rows.append(.init(row: row.row, trackRef: row.trackRef, name: row.name, role: nil,
                    matchedRoles: [], matchedCues: [], confidence: "ambiguous", reason: "duplicate_track_name",
                    accepted: false))
                continue
            }

            // Whole Unicode letter tokens, not substring matches: Brass is not Bass and
            // Bassoon is not Bass. Number suffixes and punctuation delimit user name cues.
            let tokens = Set(nameKey.split(whereSeparator: { !$0.isLetter }).map(String.init))
            let matches = organizationNameCues.compactMap { rule -> (role: String, cues: [String])? in
                let cues = rule.cues.filter(tokens.contains).sorted()
                return cues.isEmpty ? nil : (rule.role, cues)
            }
            let matchedRoles = matches.map(\.role)
            let matchedCues = matches.flatMap(\.cues).sorted()
            let role = matchedRoles.count == 1 ? matchedRoles.first : nil
            let confidence = role != nil ? "name_cue" : (matches.isEmpty ? "unknown" : "ambiguous")
            let reason = role != nil ? "single_role_name_cue"
                : (matches.isEmpty ? "no_recognized_name_cue" : "conflicting_name_cues")
            rows.append(.init(row: row.row, trackRef: row.trackRef, name: row.name, role: role,
                matchedRoles: matchedRoles, matchedCues: matchedCues, confidence: confidence,
                reason: reason, accepted: false))
            if let role, let reference = row.trackRef {
                let handle = "organization_\(ordinal)"
                targets.append(IntentTarget(handle: handle, trackRef: TargetReference(rawValue: reference)))
                membersByRole[role, default: []].append(IntentRoleMember(handle: handle, accepted: false))
            }
        }
        let roles = organizationNameCues.compactMap { rule -> OrganizationSuggestionRole? in
            guard let members = membersByRole[rule.role], !members.isEmpty else { return nil }
            return OrganizationSuggestionRole(IntentRole(role: rule.role, members: members))
        }
        let omitted = tracks.rows.count - rows.count
        return OrganizationSuggestions(schema: "logic_pro_mcp_organization_suggestions.v1",
            snapshotID: snapshotID, readOnly: true, source: "track_name", scope: scope.rawValue,
            coverage: tracks.coverage.rawValue, sourceReasons: tracks.reasons.map(\.rawValue),
            examinedRows: rows.count, omittedRows: omitted, truncated: omitted > 0, rows: rows,
            targets: targets.map(OrganizationSuggestionTarget.init), roles: roles)
    }

    private static func organizationNameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    private static func organizationReferenceIsUsable(_ reference: String) -> Bool {
        reference.hasPrefix("trk_") && reference.count > 4
            && !reference.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.controlCharacters.contains($0) }
    }

    private static func organizationSourceReasonPreventsSuggestion(
        _ reason: SessionPopulationObservation.Reason
    ) -> Bool {
        switch reason {
        case .cacheMovedDuringCapture, .noDocument, .noLiveTrackReadYet, .inspectorSubtreeContamination,
             .targetSnapshotStale, .axOccluded, .trackCacheStale, .livePopulationMoved,
             .freshTrackReadUnavailable, .domainNotRequested:
            true
        default:
            false
        }
    }

    /// These are cues in user-authored names, not Logic UI labels or instrument detection.
    /// Generic synthesis/genre words are deliberately absent. Multiple roles remain ambiguous.
    private static let organizationNameCues: [(role: String, cues: Set<String>)] = [
        ("drums", ["drum", "drums", "kick", "snare", "hihat", "cymbal", "toms", "드럼", "킥", "스네어", "하이햇", "심벌"]),
        ("bass", ["bass", "베이스"]),
        ("guitars", ["guitar", "guitars", "기타"]),
        ("keys", ["piano", "keys", "keyboard", "keyboards", "organ", "피아노", "건반", "키보드", "오르간"]),
        ("strings", ["strings", "violin", "viola", "cello", "첼로", "바이올린", "비올라", "스트링", "현악"]),
        ("brass", ["brass", "trumpet", "trombone", "tuba", "브라스", "트럼펫", "트롬본", "튜바", "금관"]),
        ("woodwinds", ["woodwind", "woodwinds", "flute", "oboe", "clarinet", "bassoon", "saxophone", "플루트", "오보에", "클라리넷", "바순", "색소폰", "목관"]),
        ("vocals", ["vocal", "vocals", "vox", "voice", "choir", "보컬", "목소리", "합창"]),
        ("effects", ["fx", "sfx", "effects", "효과음"]),
    ]
}
