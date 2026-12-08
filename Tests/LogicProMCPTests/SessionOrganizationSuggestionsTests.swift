import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Name interpretation over synthetic report rows. These fixtures do not assert anything about
/// Logic's UI, instruments, regions or audio, and the dispatcher test has no native channels.
@Suite("Read-only organization suggestions", .serialized)
struct SessionOrganizationSuggestionsTests {
    private func row(_ index: Int, _ name: String, reference: String? = nil,
                     stack: Bool? = false, placeholder: Bool? = nil) -> SessionPopulationObservation.TrackRow {
        .init(row: index, trackIndex: index, name: name, type: "audio", isStackHeader: stack,
              stackCollapsed: nil, isSelected: false, placeholder: placeholder,
              trackRef: reference ?? "trk_fixture_\(index)")
    }

    private func suggestions(_ rows: [SessionPopulationObservation.TrackRow],
                             coverage: SessionPopulationObservation.Coverage = .complete,
                             reasons: [SessionPopulationObservation.Reason] = [],
                             scope: SessionPopulationObservation.Scope = .wholeProject)
        -> ProjectSessionAudit.OrganizationSuggestions {
        let tracks = SessionPopulationObservation.TracksSection(coverage: coverage, reasons: reasons,
            witnesses: .init(firstRow: rows.first?.row, lastRow: rows.last?.row, count: rows.count,
                expectedCount: nil, expectedCountSource: nil, expectedCountMatchesRail: nil,
                hiddenTracksShown: nil), rows: rows, ambiguousTrackIndices: [], collapsedStackRows: [])
        return ProjectSessionAudit.organizationSuggestions(snapshotID: "snap_fixture", scope: scope, tracks: tracks)
    }

    @Test func englishAndKoreanCuesRemainAdvisoryAndNamesStayByteExact() {
        let names = ["  Kick_01  ", "베이스 2", "보컬-L", "피아노", "기타"]
        let result = suggestions(names.enumerated().map { row($0.offset, $0.element) })
        #expect(result.rows.map(\.role) == ["drums", "bass", "vocals", "keys", "guitars"])
        #expect(result.rows.map(\.name).map { Array($0.utf8) } == names.map { Array($0.utf8) })
        #expect(result.rows.allSatisfy { $0.confidence == "name_cue" && !$0.accepted })
        #expect(result.roles.flatMap(\.members).allSatisfy { !$0.accepted })
        #expect(result.source == "track_name")
        #expect(result.readOnly)
    }

    @Test func wholeTokensDoNotTurnBrassOrBassoonIntoBass() {
        let result = suggestions([row(0, "Brass"), row(1, "Bassoon"), row(2, "embassy"), row(3, "keyboardist")])
        #expect(result.rows.map(\.role) == ["brass", "woodwinds", nil, nil])
        #expect(result.rows[0].matchedCues == ["brass"])
        #expect(result.rows[1].matchedCues == ["bassoon"])
        #expect(result.rows[2].reason == "no_recognized_name_cue")
        #expect(result.rows[3].reason == "no_recognized_name_cue")
    }

    @Test func vocalAbbreviationInAFileStyleNameIsOnlyAnUnacceptedNameCue() {
        let name = "Lead_Vox_01.wav"
        let result = suggestions([row(0, name)])
        #expect(result.rows[0].name == name)
        #expect(result.rows[0].role == "vocals")
        #expect(result.rows[0].matchedCues == ["vox"])
        #expect(result.rows[0].confidence == "name_cue")
        #expect(!result.rows[0].accepted)
        #expect(result.roles.flatMap(\.members).allSatisfy { !$0.accepted })
        #expect(result.source == "track_name")
    }

    @Test func conflictingAndGenericNamesDoNotAcquireRolesOrTargets() {
        let result = suggestions([row(0, "Bass Guitar"), row(1, "Kick Vocal"), row(2, "Synth Pad"), row(3, "Audio 01")])
        #expect(result.rows.allSatisfy { $0.role == nil && !$0.accepted })
        #expect(result.rows[0].matchedRoles == ["bass", "guitars"])
        #expect(result.rows[1].matchedRoles == ["drums", "vocals"])
        #expect(result.rows.prefix(2).allSatisfy { $0.reason == "conflicting_name_cues" })
        #expect(result.rows.suffix(2).allSatisfy { $0.confidence == "unknown" })
        #expect(result.targets.isEmpty)
        #expect(result.roles.isEmpty)
    }

    @Test func duplicateNamesAndReferencesDoNotPickTheFirstTrack() {
        let result = suggestions([row(0, "Kick"), row(1, " KICK "),
                                  row(2, "Bass", reference: "trk_shared"), row(3, "Piano", reference: "trk_shared")])
        #expect(result.rows.prefix(2).allSatisfy { $0.reason == "duplicate_track_name" })
        #expect(result.rows.suffix(2).allSatisfy { $0.reason == "duplicate_track_reference" })
        #expect(result.rows.allSatisfy { $0.role == nil })
        #expect(result.targets.isEmpty)
    }

    @Test func duplicatesOutsideTheOutputBoundStillMakeIncludedRowsAmbiguous() {
        let limit = ProjectSessionAudit.organizationSuggestionRowLimit
        var rows = (0...limit).map { row($0, "Audio \($0)") }
        rows[0] = row(0, "Kick")
        rows[limit] = row(limit, "kick")
        let result = suggestions(rows)
        #expect(result.rows.count == 128)
        #expect(result.examinedRows == 128)
        #expect(result.omittedRows == 1)
        #expect(result.truncated)
        #expect(result.rows[0].reason == "duplicate_track_name")
        #expect(result.roles.isEmpty)
    }

    @Test func sixtyTrackAdvisoryIncludesEveryRowWithoutAcceptingAnyChange() {
        let result = suggestions((0..<60).map { row($0, "Lead_Vox_\($0).wav") })
        #expect(result.rows.count == 60)
        #expect(result.examinedRows == 60)
        #expect(result.omittedRows == 0)
        #expect(!result.truncated)
        #expect(result.rows.allSatisfy { $0.role == "vocals" && !$0.accepted })
        #expect(result.targets.count == 60)
        #expect(result.roles.count == 1)
        #expect(result.roles[0].members.count == 60)
        #expect(result.roles[0].members.allSatisfy { !$0.accepted })
        #expect(result.readOnly)
    }

    @Test func unsupportedIdentityAndStackRowsStayUnchanged() {
        let missing = SessionPopulationObservation.TrackRow(row: 0, trackIndex: 0, name: "Kick", type: "audio",
            isStackHeader: false, stackCollapsed: nil, isSelected: false, placeholder: nil, trackRef: nil)
        let result = suggestions([missing, row(1, "Bass", reference: "mix_fixture"),
                                  row(2, "Drums", stack: true), row(3, "Vocals", stack: nil),
                                  row(4, "Piano", placeholder: true)])
        #expect(result.rows.map(\.reason) == ["track_reference_unavailable", "track_reference_unavailable",
            "stack_header", "stack_state_unobserved", "placeholder_track"])
        #expect(result.rows.allSatisfy { $0.role == nil && $0.confidence == "unavailable" })
        #expect(result.targets.isEmpty)
        #expect(result.roles.isEmpty)
    }

    @Test(arguments: [SessionPopulationObservation.Coverage.unavailable, .unstable])
    func unavailablePopulationCannotBecomeCurrentSuggestions(coverage: SessionPopulationObservation.Coverage) {
        let result = suggestions([row(0, "Kick")], coverage: coverage)
        #expect(result.coverage == coverage.rawValue)
        #expect(result.rows[0].reason == "source_unavailable_or_stale")
        #expect(result.roles.isEmpty)
    }

    @Test func stalePartialSourceDoesNotMasqueradeAsFreshNameEvidence() {
        let result = suggestions([row(0, "Kick")], coverage: .partial, reasons: [.trackCacheStale])
        #expect(result.sourceReasons == ["track_cache_stale"])
        #expect(result.rows[0].role == nil)
        #expect(result.roles.isEmpty)
    }

    @Test func scopedPartialPopulationIsPreservedAndNoGlobalCompletenessIsInvented() {
        let result = suggestions([row(0, "Kick")], coverage: .partial,
            reasons: [.hiddenTracksUnobserved], scope: .selection)
        #expect(result.snapshotID == "snap_fixture")
        #expect(result.scope == "selection")
        #expect(result.coverage == "partial")
        #expect(result.sourceReasons == ["hidden_tracks_unobserved"])
        #expect(result.rows[0].role == "drums")
        #expect(!result.truncated)
        #expect(result.omittedRows == 0)
    }

    @Test func emittedTargetsAndUnacceptedRolesFitTheExistingIntentParser() throws {
        let result = suggestions([row(0, "Kick"), row(1, "Snare")])
        let encoded = try JSONEncoder().encode(result)
        let wire = try JSONDecoder().decode(Value.self, from: encoded)
        let object = try #require(wire.objectValue)
        let targets = try #require(object["targets"])
        let roles = try #require(object["roles"])
        let parsed = ProjectSessionAudit.parseIntentPolicy([
            "schema": .string(ProjectSessionAudit.intentPolicySchema),
            "targets": targets, "roles": roles, "outputs": .array([]),
        ])
        guard case .accepted(let policy) = parsed else {
            Issue.record("Name candidates must use the existing intent-policy components")
            return
        }
        #expect(policy.targets.count == 2)
        #expect(policy.roles.count == 1)
        #expect(policy.roles[0].members.allSatisfy { !$0.accepted })
        #expect(!object.keys.contains("plan_id"))
        #expect(!object.keys.contains("steps"))
        #expect(!object.keys.contains("names"))
        #expect(!object.keys.contains("colors"))
        #expect(!object.keys.contains("stacks"))
        #expect(try JSONDecoder().decode(ProjectSessionAudit.OrganizationSuggestions.self, from: encoded) == result)
    }

    @Test func optedInInspectionUsesTheSameSnapshotAndRetainsItsOriginalSuggestionBytes() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let cache = StateCache()
            let registry = TargetRegistry()
            await cache.updateProject(ProjectInfo(name: "Fixture", filePath: "/tmp/OrganizationFixture.logicx"))
            var kick = TrackState(id: 0, name: "Kick", type: .audio)
            kick.isStackHeader = false
            await cache.updateTracks([kick])
            let result = await ProjectDispatcher.handle(command: "inspect_session",
                params: ["include_organization_suggestions": .bool(true)], router: ChannelRouter(),
                cache: cache, targetRegistry: registry, cleanupAuditFileReader: .unavailable)
            #expect(result.isError != true)
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            let snapshotID = try #require(body["snapshot_id"] as? String)
            let advisory = try #require(body["organization_suggestions"] as? [String: Any])
            #expect(advisory["snapshot_id"] as? String == snapshotID)
            #expect(advisory["source"] as? String == "track_name")
            let tracks = try #require(body["tracks"] as? [String: Any])
            #expect(advisory["coverage"] as? String == tracks["coverage"] as? String)
            #expect(advisory["read_only"] as? Bool == true)
            let rows = try #require(advisory["rows"] as? [[String: Any]])
            #expect(rows.first?["role"] as? String == "drums")
            #expect(rows.first?["accepted"] as? Bool == false)
            #expect(rows.first?["name"] as? String == "Kick")
            let retained = await ProjectDispatcher.handle(command: "inspect_session",
                params: ["snapshot_id": .string(snapshotID)], router: ChannelRouter(), cache: cache,
                targetRegistry: registry, cleanupAuditFileReader: .unavailable)
            #expect(sharedToolText(retained) == sharedToolText(result))
        }
    }
}
