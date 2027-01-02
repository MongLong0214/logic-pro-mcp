@preconcurrency import ApplicationServices
import Foundation
import Testing
import MCP
@testable import LogicProMCP

@Suite("Issue1688 organize dry-run plan")
struct Issue1688OrganizePlanTests {
    @Test func groupPreferences() throws {
        let options = try OfflineOrganize.parseOptions(["group_order": .array([.string("drums")]),
            "group_colors": .object(["vocals": .int(11), "other": .int(96), "drums": .string("yellow")])])
        let overrides = try #require(SessionOrganizePlanner.parseOverrides(.array([
            .object(["target_ref": .string("trk_0"), "color": .int(45)])])))
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p",
            inputs: [input(0, "Kick"), input(1, "Vox"), input(2, "Take")], overrides: overrides, options: options)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["color"] as? Int } == [45, 11, 96])
        #expect(options.groupOrder.prefix(3) == [.drums, .vocals, .bass])
        for invalid in [Value.int(0), .int(97), .double(1.5)] {
            #expect(SessionOrganizePlanner.parseOverrides(.array([
                .object(["target_ref": .string("trk_0"), "color": invalid])])) == nil)
        }
    }

    @Test func excludesRequireUniqueKnownReferencesWithoutOverrides() async throws {
        let fixture = try await Self.labelledInspection()
        let ref = Value.string(try #require(fixture.refs.first))
        for list in [[ref, ref], [.string("trk_missing")], [ref]] {
            let args: [String: Value] = ["snapshot_id": .string(fixture.snapshot), "exclude": .array(list),
                "overrides": .array(list == [ref] ? [.object(["target_ref": ref, "name": .string("Kick")])] : [])]
            let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
                await ProjectDispatcher.handle(command: "organize_plan", params: args, router: ChannelRouter(),
                    cache: fixture.cache, targetRegistry: fixture.registry)
            }
            let answer = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(answer["error"] as? String == "invalid_params")
        }
    }

    @Test(arguments: [true, false])
    func secondPlanPreservesOldStack(folded: Bool) throws {
        var member = input(1, "Bass_01.wav")
        member.inStack = true
        let header = input(0, "Bass", .unknown, stack: true)
        let rows = folded ? [header] : [header, member]
        var plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p", inputs: rows, overrides: [])
        SessionOrganizePlanner.preview(&plan, changesOnly: true, expires: 60)
        #expect(plan["execution_mode"] as? String == "no_changes")
        #expect(plan["apply"] == nil)
        let changed = try #require(plan["tracks"] as? [[String: Any]])
        #expect(changed.isEmpty)
    }

    @Test func memberOnlyReceivesExplicitFields() throws {
        var member = input(0, "Kick_1.wav")
        member.inStack = true
        #expect(SessionOrganizePlanner.excludedReason(member) == "existing_stack_member")
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p", inputs: [member, input(1, "Kick_2")],
            overrides: [.init(targetRef: "trk_0", group: .drums, name: "Kick")], exclude: ["trk_1"])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["kind"] as? String } == ["rename"])
        let rows = try #require(plan["tracks"] as? [[String: Any]])
        #expect(rows.last?["excluded"] as? String == "excluded_by_request")
    }

    @Test func gatheringCannotMovePastFirstSingleton() throws {
        let inputs = [input(0, "Bass"), input(1, "Kick"), input(2, "Snare")]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p", inputs: inputs, overrides: [])
        var steps = try #require(plan["steps"] as? [[String: Any]])
        let layout = SessionOrganizePlanner.nativeLayout(steps: &steps, inputs: inputs,
            desired: ["trk_1", "trk_2", "trk_0"], summing: false)
        #expect(layout.order.first == "trk_0")
        #expect(steps.first { $0["kind"] as? String == "move" }?["reason"] as? String == "move_first_track_fixed")
        let deferred = steps.filter { $0["kind"] as? String == "move" && $0["executable"] as? Bool != true }
        #expect(deferred.compactMap { $0["target_ref"] as? String } == ["trk_1", "trk_2"])
    }

    @Test func permanentFoldersSatisfyMovesAroundPreservedTracks() throws {
        var member = input(7, "Inside")
        member.inStack = true
        let tracks = [input(0, "Vox 1"), input(1, "Snare 1"), input(2, "Skip"), input(3, "Take 907"),
                      input(4, "Vox 2"), input(5, "Snare 2"), input(6, "Old", stack: true), member, input(8, "Return", .aux)]
        let refs = tracks.compactMap(\.targetRef)
        var steps: [[String: Any]] = [
            ["kind": "move", "target_ref": refs[4], "executable": false],
            ["kind": "stack", "members": [refs[0], refs[4]]],
            ["kind": "stack", "members": [refs[1], refs[5]]]]
        let layout = SessionOrganizePlanner.nativeLayout(steps: &steps, inputs: tracks,
            desired: [0, 4, 3, 1, 5].map { refs[$0] }, summing: false,
            excluded: [refs[2]], unclassified: [refs[3]])
        #expect(layout.order == [0, 4, 1, 5, 2, 3, 6, 7, 8].map { refs[$0] })
        #expect(steps.compactMap { $0["kind"] as? String } == ["stack", "stack"])
        #expect(layout.actions.count == 2)
    }

    @Test func temporaryFolderPreview() {
        let inputs = [input(0, "A"), input(1, "B"), input(2, "C"), input(3, "D")]
        var steps: [[String: Any]] = [["kind": "move"]]
        let desired = ["trk_0", "trk_1", "trk_3", "trk_2"]
        let plan = SessionOrganizePlanner.nativeLayout(steps: &steps, inputs: inputs, desired: desired, summing: false)
        #expect(plan.order == desired)
        #expect(plan.actions.first?.objectValue?["tracks"] == .array([.string("trk_1"), .string("trk_3")]))
        #expect(steps.first?["via"] as? String == "temporary_folder")
    }

    @Test(arguments: [true, false])
    func nativeSortAndStackFollowTheExactPreview(summing: Bool) throws {
        let tracks = [input(0, "Cello"), input(1, "Alto"), input(2, "Bass")]
        let members = ["trk_1", "trk_2"]
        let initial: [[String: Any]] = [
            ["kind": "move", "executable": false],
            ["kind": "stack", "group": "vocals", "members": members, "executable": false]]
        var steps = initial
        let sorted = members + ["trk_0"]
        let plan = SessionOrganizePlanner.nativeLayout(steps: &steps, inputs: tracks, desired: sorted, summing: summing, inverse: .audioChannel)
        var unproven = initial
        let refused = SessionOrganizePlanner.nativeLayout(steps: &unproven, inputs: tracks,
            desired: sorted, summing: summing)
        #expect(refused.order == ["trk_0", "trk_1", "trk_2"])
        #expect(plan.actions.first?.objectValue?["inverse_criterion"] == .string("audio_channel"))
        #expect(plan.order == sorted)
        #expect(plan.actions.compactMap { $0.objectValue?["kind"]?.stringValue } == ["sort", "stack"])
        let stack = try #require(plan.actions.last?.objectValue)
        #expect(stack["stack"] == .string(summing ? "summing" : "folder"))
        #expect(stack["name"] == .string("Vocals"))
        #expect(steps.last?["name"] as? String == "Vocals")
        #expect(stack["members"] == .array(members.map(Value.string)))
        #expect(stack["parent_before"] == .string("root"))
        #expect(stack["parent_after"] == stack["id"])
        if summing {
            let aux = try #require(stack["new_aux"]?.objectValue)
            #expect(aux["sources"] == stack["members"])
            #expect(aux["output"] == .string("original_common_output"))
        } else {
            #expect(stack["new_aux"] == nil)
        }
        var blocked = initial
        blocked[1]["members"] = ["trk_0", "trk_2"]
        let arbitrary = SessionOrganizePlanner.nativeLayout(steps: &blocked, inputs: tracks,
            desired: ["trk_2", "trk_1", "trk_0"], summing: summing)
        #expect(arbitrary.actions.count == 1)
        #expect(arbitrary.order == ["trk_0", "trk_2", "trk_1"])
    }

    @Test func stackOnlyTwinsBindSavedIdentitiesAndSaveConsent() throws {
        let inputs = [input(0, "Kick"), input(1, "Kick")]
        let data = try LogicProjectData(bytes: OfflineOrganizeTests.projectBytes(["Kick", "Kick"]))
        let rows = try OfflineOrganize.rows(data)
        let ids = try #require(SessionOrganizePlanner.twinIDs(inputs, saved: (rows, [0, 1])))
        #expect(Set(ids.values).count == 2)
        #expect(SessionOrganizePlanner.twinIDs(inputs, saved: nil) == nil)
        let naming = #"{"steps":[],"executable":true}"#
        let layout = Value.object(["kind": .string("stack"), "members": .array([.string("trk_0"), .string("trk_1")])])
        let plan = try SessionOrganizePlanner.includingColors([], layout: [layout], twinIDs: ids, in: naming)
        let body = try #require(try JSONDecoder().decode(Value.self, from: Data(plan.json.utf8)).objectValue)
        #expect(plan.id.hasPrefix("plan_save_"))
        #expect(body["save"] == .bool(true))
        #expect(body["layout_row_ids"] == .object(ids.mapValues(Value.string)))
        #expect(body["steps"] == .array([layout]))
        #expect(body["color_keeps"] == nil)
    }

    @Test func headerNameChangesApprovalDigest() throws {
        let naming = #"{"steps":[],"executable":true}"#
        func digest(_ title: String) throws -> String {
            let layout = Value.object(["kind": .string("stack"), "name": .string(title)])
            return try SessionOrganizePlanner.includingColors([], layout: [layout], in: naming).digest
        }
        let first = try digest("Vocals")
        let second = try digest("Drums")
        #expect(first != second)
    }

    @Test func oneColorStepCarriesEveryReference() throws {
        let naming = #"{"steps":[],"executable":true}"#
        let changes: [Value] = ["a", "b"].map { ref in
            .object(["target_ref": .string(ref), "before": .object(["color": .int(81)]), "after": .object(["color": .int(11)])])
        }
        let plan = try SessionOrganizePlanner.includingColors(changes, in: naming)
        let body = try #require(try JSONDecoder().decode(Value.self, from: Data(plan.json.utf8)).objectValue)
        let steps = try #require(body["steps"]?.arrayValue)
        #expect(steps.count == 1)
        #expect(steps.first?.objectValue?["colors"] == .array(changes))
    }

    @Test func paletteSaveIsPartOfTheApprovedDigest() throws {
        let naming = #"{"steps":[{"kind":"name","id":"n"}],"executable":true}"#
        func plan(_ index: Int) throws -> ProjectSessionAudit.CanonicalRepairPlan {
            try SessionOrganizePlanner.includingColors([.object(["kind": .string("color"),
                "after": .object(["color": .int(index)])])], in: naming)
        }
        let first = try plan(73)
        let second = try plan(81)
        #expect(first.digest != second.digest)
        var args: [String: Value] = ["plan_id": .string(first.id), "confirmed": .bool(true),
            "digest": .string(first.digest), "idempotency_key": .string("palette-test")]
        #expect(ApprovedSessionRepair.ApplyRequest.parse(args) != nil)
        args["save"] = .bool(true)
        #expect(ApprovedSessionRepair.ApplyRequest.parse(args) == nil)
        let body = try #require(try JSONDecoder().decode(Value.self, from: Data(first.json.utf8)).objectValue)
        #expect(body["save"] == .bool(true))
        let scope = try #require(body["save_scope"]?.stringValue)
        #expect(!scope.isEmpty)
        #expect(body["preview"] == body["steps"])
        #expect(body["steps"]?.arrayValue?.first?.objectValue?["kind"] == .string("color"))
    }

    @Test func instrumentKeywordAloneDoesNotAuthorizeEdits() throws {
        let tracks = [input(0, "Kick", .softwareInstrument), input(1, "Snare", .softwareInstrument)]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: tracks, overrides: [])
        let actions = try #require(plan["steps"] as? [[String: Any]])
        #expect(actions.isEmpty)
        #expect(OfflineOrganize.instrumentName(.au(type: "aumu", subtype: "ANML", manufacturer: "CLEM")) == "Drum Kit Designer")
        #expect(OfflineOrganize.instrumentName(.au(type: "aumu", subtype: "InWr", manufacturer: "CLEM")) == nil)
    }

    @Test func colorKeepsAndReceiverInventoryAreRetained() throws {
        let naming = #"{"steps":[{"kind":"name","id":"n"}],"executable":true}"#
        let color = Value.object(["color": .int(73)])
        let keep = Value.object(["kind": .string("color"), "before": color, "after": color])
        let aux = Value.object(["count": .int(1)])
        let stack = Value.object(["kind": .string("stack"), "new_aux": aux])
        let plan = try SessionOrganizePlanner.includingColors([keep], layout: [stack], in: naming)
        let body = try #require(try JSONDecoder().decode(Value.self, from: Data(plan.json.utf8)).objectValue)
        #expect(body["color_keeps"] == .array([keep]))
        #expect(body["new_object_inventory"] == .array([aux]))
        #expect(body["steps"]?.arrayValue?.count == 2)
    }

    @Test func admissionReservesTheNextOperationsReadback() {
        let step = SagaStep(operationID: .tracksStack, targetRef: nil, params: [:],
                            expectedInverse: .init(operationID: .tracksStack, valueParameter: "grouped"))
        #expect(ApprovedSessionRepair.stepBudget(step) == 2 * DeadlineClass.medium.seconds)
        #expect(ApprovedSessionRepair.stepBudget(step) > ApprovedSessionRepair.nameStepBudget)
    }

    @Test func finalNameClassifiesWithoutAutomaticCleaning() throws {
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "Audio 14"), input(1, "Kick_1.wav")],
            overrides: [.init(targetRef: "trk_0", group: nil, name: "Lead Vox")], cleanNames: false)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["to"] as? String } == ["Lead Vox"])
        #expect(steps.first { $0["color"] != nil }?["color"] as? String == "red")
    }

    @Test func conflictingSureSignsNeedAnOverride() throws {
        var track = input(0, "Bass_1.wav")
        track.evidence = [.init(signal: "patch", value: "Bass", group: .bass, sure: true),
                          .init(signal: "session_player_region", value: "Piano", group: .keys, sure: true)]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: [track], overrides: [])
        let row = try #require((plan["tracks"] as? [[String: Any]])?.first)
        let disagree = try #require(row["disagree"] as? Bool)
        #expect(disagree)
        #expect((plan["steps"] as? [[String: Any]])?.count == 0)
        let resolved = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: [track],
            overrides: [.init(targetRef: "trk_0", group: .keys, name: nil)])
        #expect((resolved["tracks"] as? [[String: Any]])?.first?["group"] as? String == "keys")
    }

    @Test func foldedMembersParticipateInFinalNames() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        var data = try LogicProjectData(bytes: OfflineOrganizeTests.projectBytes(["A", "Kick", "Vox"]))
        try data.createTrackStack(name: "Pair", members: ["Audio 2", "Audio 3"])
        let file = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: data.bytes)
        let saved = try #require(SessionOrganizePlanner.savedRows(path: file.path, digest: OfflineOrganize.sha256(data.bytes),
            live: [.init(name: "A"), .init(name: "Pair", isStackHeader: true, collapsed: true)]))
        #expect(saved.visible == [0, 1])
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p",
            inputs: [input(0, "A"), input(1, "Pair", stack: true)],
            overrides: [.init(targetRef: "trk_0", group: nil, name: "Kick")], hiddenNames: [2: saved.rows[2].name])
        #expect(plan["error"] as? String == "invalid_params")
    }

    @Test func duplicatesUseFinalNamesIncludingStackHeaders() {
        let inputs = [input(0, "Bass"), input(1, "Kick"), input(2, "Pad"), input(3, "Pad"),
                      input(4, "Vox.wav"), input(5, "Folder", stack: true)]
        for name in ["Kick", "Vox", "Folder"] {
            let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs,
                overrides: [.init(targetRef: "trk_0", group: nil, name: name)])
            #expect((plan["duplicate_names"] as? [[String: Any]])?.first?["name"] as? String == name)
        }
        let swap = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs,
            overrides: [.init(targetRef: "trk_0", group: nil, name: "Kick"), .init(targetRef: "trk_1", group: nil, name: "Bass")])
        #expect(swap["duplicate_names"] == nil)
    }

    @Test func savedEvidenceWinsOverEditableName() throws {
        let input = SessionOrganizePlanner.Input(trackIndex: 0, name: "Kick", type: .softwareInstrument,
            isStackHeader: false, targetRef: "trk_a", evidence: [
                .init(signal: "instrument", value: "Bass", group: .bass, sure: true)])
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: [input], overrides: [])
        let row = try #require((plan["tracks"] as? [[String: Any]])?.first)
        #expect(row["group"] as? String == "bass")
        #expect(row["signal"] as? String == "instrument")
    }

    @Test(arguments: [30, 60, 128, 129])
    func wholeNamingIntent(count: Int) throws {
        let steps: [[String: Any]] = (0..<count).map { i in
            ["kind": "rename", "executable": true, "target_ref": "trk_\(i)", "to": "Take \(i)"]
        }
        let intent = SessionOrganizePlanner.namingIntent(["snapshot_id": "s", "project_ref": "prj_1",
            "unmatched_overrides": [String](), "steps": steps])
        if count > 128 { #expect(intent == nil); return }
        let fields = try #require(intent)
        let policy = try #require(fields["policy"]?.objectValue)
        guard case .accepted(let parsed) = ProjectSessionAudit.parseIntentPolicy(policy) else {
            Issue.record("Name policy refused"); return
        }
        #expect(ProjectSessionAudit.parseApprovedNames(fields["names"], policy: parsed)?.count == count)
    }

    private func input(_ index: Int, _ name: String, _ type: TrackType = .audio,
                       stack: Bool? = false, ref: String? = nil) -> SessionOrganizePlanner.Input {
        .init(trackIndex: index, name: name, type: type, isStackHeader: stack, targetRef: ref ?? "trk_\(index)")
    }

    @Test("type first, then ten-language keywords; default names stay unclassified")
    func classification() {
        #expect(SessionOrganizePlanner.classify(name: "Audio 14", type: .drummer).group == .drums)
        #expect(SessionOrganizePlanner.classify(name: "Audio 14", type: .drummer).signal == .trackType)
        #expect(SessionOrganizePlanner.classify(name: "Audio 14", type: .audio).signal == .none)
        #expect(SessionOrganizePlanner.classify(name: "Inst 3", type: .softwareInstrument).group == .other)
        #expect(SessionOrganizePlanner.classify(name: "Lead_Vox_01.wav", type: .audio).group == .vocals)
        #expect(SessionOrganizePlanner.classify(name: "Kick2", type: .audio).group == .drums)
        for name in ["Hi-Hat 1", "Open Hi-Hats", "Accent Snares", "Cymbals", "Rim - Future Flex", "Shaker 2", "Crash"] {   // names in Logic's own templates
            #expect(SessionOrganizePlanner.classify(name: name, type: .softwareInstrument).group == .drums)
        }
        #expect(SessionOrganizePlanner.classify(name: "Bassoon", type: .audio).group == .orchestral)
        #expect(SessionOrganizePlanner.classify(name: "Sub Bass", type: .audio).group == .bass)
        #expect(SessionOrganizePlanner.classify(name: "보컬 메인", type: .audio).group == .vocals)
        #expect(SessionOrganizePlanner.classify(name: "ドラム", type: .audio).group == .drums)
        #expect(SessionOrganizePlanner.classify(name: "钢琴", type: .audio).group == .keys)
        #expect(SessionOrganizePlanner.classify(name: "Gitarre", type: .audio).group == .guitars)
    }

    @Test("a repeated copy suffix goes in every language Logic has", arguments: [
        ("Kick copy copy", "Kick copy"), ("Kick copy 2 copy 3", "Kick copy 2"), ("Kick Kopie Kopie 2", "Kick Kopie"),
        ("Kick copia copia", "Kick copia"), ("Kick copie copie", "Kick copie"), ("Kickのコピーのコピー2", "Kickのコピー"),
        ("킥 복사본 복사본 2", "킥 복사본"), ("Kick - cópia - cópia", "Kick - cópia"), ("Kick_副本_副本2", "Kick 副本"), ("Kick拷貝拷貝", "Kick拷貝"),
    ])
    func repeatedCopySuffix(name: String, collapsed: String) {
        let alone = SessionOrganizePlanner.clean(name, taken: [])
        #expect(alone.name == collapsed && alone.rules.last == "copy_suffix" && alone.left != nil)
        // With the bare track beside it, it is a copy for certain, and gets a number of its own.
        let stem = name.hasPrefix("킥") ? "킥" : "Kick"
        #expect(SessionOrganizePlanner.clean(name, taken: [stem]).name == stem + " 2")
        #expect(SessionOrganizePlanner.clean(name, taken: [stem, stem + " 2"]).name == stem + " 3")
    }

    @Test("Logic's own mark of a copy goes also when it stands once", arguments: AXLocalePolicy.copyMarks.map { "Kick " + $0 }
        + ["Kopie von „Kick“", "“Kick”的拷贝", "「Kick」的拷貝"])
    func logicCopyMark(name: String) {
        #expect(SessionOrganizePlanner.clean(name, taken: []) == .init(name: "Kick", rules: ["copy_suffix"]))
    }

    @Test("the Finder's words for a copied file are read from this Mac in Logic's ten languages")
    func finderWords() {
        let forms = SessionOrganizePlanner.finderCopyForms.map { $0.open + "X" + $0.close }
        #expect(forms == ["X copy", "X Kopie", "X copia", "X copie", "X copia", "Xのコピー", "X 복사본", "X - cópia", "X 副本", "X拷貝"])
    }

    @Test("a name that may mean the word is kept and named", arguments: ["Hard copy", "Hard copy 2", "Copia de seguridad", "Safety copy", "백업 복사본"])
    func copyAsMeaning(name: String) {
        let kept = SessionOrganizePlanner.clean(name, taken: ["Kick"])
        #expect(kept.name == name && kept.rules.isEmpty && kept.left != nil)
    }

    @Test("a word that only looks like the suffix is no suffix", arguments: ["copy", "Copy", "Hardcopy", "Hard Copy", "Copycat", "Legit Copy Bass", "Kopie", "copy 2", "*copied", "Photocopy 2"])
    func noCopySuffix(name: String) {
        #expect(SessionOrganizePlanner.clean(name, taken: ["Kick", "Hard"]) == .init(name: name))
    }

    @Test("the rules that changed a name are listed")
    func cleanupRules() {
        #expect(SessionOrganizePlanner.clean("Lead_Vox copy.wav", taken: ["Lead Vox"])
            == .init(name: "Lead Vox 2", rules: ["audio_file_extension", "underscores_and_spaces", "copy_suffix"]))
        #expect(SessionOrganizePlanner.clean("Kick.wav", taken: []).rules == ["audio_file_extension"])
        #expect(SessionOrganizePlanner.clean(" Kick", taken: []).rules == ["underscores_and_spaces"])
    }

    @Test("name cleanup strips audio extensions and underscores only")
    func cleanup() {
        #expect(SessionOrganizePlanner.cleanName("Lead_Vox_01.wav") == "Lead Vox 01")
        #expect(SessionOrganizePlanner.cleanName("Kick  In.AIFF") == "Kick In")
        #expect(SessionOrganizePlanner.cleanName("v1.2") == "v1.2")
        #expect(SessionOrganizePlanner.cleanName(".wav") == ".wav")
        #expect(SessionOrganizePlanner.cleanName("Lead_Vox.WAV ") == "Lead Vox")
    }

    @Test("plan lists rename, color and move with target_ref; preserved tracks get no steps")
    func plan() throws {
        let inputs = [
            input(0, "Audio 1"),
            input(1, "Lead_Vox.wav"),
            input(2, "Kick"),
            input(3, "Aux 1", .aux),
            input(4, "Stereo Out", .master),
            // #1688 “Names alone never establish an instrument.”
            .init(trackIndex: 5, name: "Pad", type: .softwareInstrument, isStackHeader: false,
                  targetRef: "trk_5", evidence: [.init(signal: "patch", value: "Synth", group: .synths, sure: true)]),
            input(6, "Mystery", ref: nil).withoutRef(),
        ]
        let overrides = [SessionOrganizePlanner.Override(targetRef: "trk_0", group: .fx, name: nil),
                         SessionOrganizePlanner.Override(targetRef: "trk_4", group: .keys, name: nil)]
        let plan = SessionOrganizePlanner.plan(snapshotID: "snap", projectRef: "prj_1", inputs: inputs, overrides: overrides)
        #expect(plan["execution_mode"] as? String == "dry_run_only")
        let writeAttempted = try #require(plan["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(plan["organizable_count"] as? Int == 4)
        #expect(plan["unclassified_count"] as? Int == 0)
        #expect(plan["unmatched_overrides"] as? [String] == ["trk_4"])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        let renames = steps.filter { $0["kind"] as? String == "rename" }
        #expect(renames.count == 1)
        #expect(renames.first?["target_ref"] as? String == "trk_1")
        #expect(renames.first?["to"] as? String == "Lead Vox")
        let renameExecutable = try #require(renames.first?["executable"] as? Bool)
        #expect(renameExecutable)
        let colors = steps.filter { $0["kind"] as? String == "color" }
        #expect(Set(colors.compactMap { $0["target_ref"] as? String }) == ["trk_0", "trk_1", "trk_2", "trk_5"])
        #expect(colors.allSatisfy { $0["executable"] as? Bool == false })
        // Order: vocals (trk_1), drums (trk_2), synths (trk_5), fx (trk_0).
        #expect(replay(["trk_0", "trk_1", "trk_2", "trk_5"], steps) == ["trk_1", "trk_2", "trk_5", "trk_0"])
        #expect(plan["planned_order"] as? [String] == ["trk_1", "trk_2", "trk_5", "trk_0"])
        #expect(!steps.contains { ["trk_3", "trk_4"].contains($0["target_ref"] as? String) })
        #expect(JSONSerialization.isValidJSONObject(plan))
    }

    @Test("an already organized session yields no moves and reports unclassified tracks")
    func noOp() {
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "Vox"), input(1, "Audio 2")], overrides: [])
        let steps = plan["steps"] as? [[String: Any]] ?? []
        #expect(!steps.contains { $0["kind"] as? String == "move" })
        #expect(plan["unclassified_count"] as? Int == 1)
        #expect(plan["unclassified_ratio"] as? Double == 0.5)
    }

    private func replay(_ start: [String], _ steps: [[String: Any]]) -> [String] {
        var order = start
        for step in steps where step["kind"] as? String == "move" {
            let ref = step["target_ref"] as! String
            order.remove(at: order.firstIndex(of: ref)!)
            order.insert(ref, at: step["to_position"] as! Int)
        }
        return order
    }

    @Test("replaying the emitted moves yields the planned order; unclassified tracks stay put")
    func moveReplay() {
        let names = ["Guitar", "Audio 14", "Kick", "Vox", "Bass"]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: names.enumerated().map { input($0.offset, $0.element) }, overrides: [])
        let steps = plan["steps"] as? [[String: Any]] ?? []
        let start = names.indices.map { "trk_\($0)" }
        #expect(!steps.contains { $0["kind"] as? String == "move" && $0["target_ref"] as? String == "trk_1" })
        // vocals, drums, bass, guitars fill positions 0,2,3,4; "Audio 14" keeps position 1.
        #expect(replay(start, steps) == ["trk_3", "trk_1", "trk_2", "trk_4", "trk_0"])
        #expect(plan["planned_order"] as? [String] == ["trk_3", "trk_1", "trk_2", "trk_4", "trk_0"])
    }

    @Test(arguments: [true, false])
    func gatheringNeedsAUsableInverse(header: Bool) {
        let inputs = [input(0, "Kick"), input(1, "Vocals", stack: header), input(2, "Snare")]
        var steps: [[String: Any]] = [["kind": "stack", "members": ["trk_0", "trk_2"], "executable": false]]
        let layout = SessionOrganizePlanner.nativeLayout(steps: &steps, inputs: inputs, desired: [], summing: false)
        #expect(layout.actions.count == (header ? 0 : 1))
    }

    @Test func gathersAroundPreservedRows() throws {
        let inputs = [input(0, "Kick"), input(1, "Vocals", .unknown, stack: true), input(2, "Return", .aux),
                      input(3, "Mystery", .unknown), input(4, "Snare"), input(5, "Vox"), input(6, "Vox 2")]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p", inputs: inputs, overrides: [])
        var steps = try #require(plan["steps"] as? [[String: Any]])
        let layout = SessionOrganizePlanner.nativeLayout(steps: &steps, inputs: inputs,
            desired: try #require(plan["planned_order"] as? [String]), summing: false)
        #expect(layout.order == inputs.compactMap(\.targetRef))
        #expect(layout.actions.isEmpty)
        let stack = try #require(steps.first { $0["kind"] as? String == "stack" })
        let executable = try #require(stack["executable"] as? Bool)
        #expect(!executable)
        #expect(SessionOrganizePlanner.excludedReason(inputs[1]) == "stack_header_preserved")
    }

    @Test func overridesCannotGrantEligibility() throws {
        let inputs = [input(0, "Vox_FX", .unknown), input(1, "Bass", .audio, stack: nil),
                      input(2, "Solo", .master), input(3, "Chorus", .bus), input(4, "Lead", .aux)]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs,
            overrides: inputs.indices.map { .init(targetRef: "trk_\($0)", group: .drums, name: "Kick") })
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.isEmpty)
        #expect(plan["organizable_count"] as? Int == 0)
    }

    @Test func renameUsesTheWritersByteEquality() throws {
        let a = "\u{00E9}", b = "e\u{0301}"
        for (before, after) in [(a, b), (b, a), (a, a)] {
            let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: [input(0, before)],
                overrides: [.init(targetRef: "trk_0", group: nil, name: after)])
            let steps = try #require(plan["steps"] as? [[String: Any]])
            let renames = steps.filter { $0["kind"] as? String == "rename" }
            if before.utf8.elementsEqual(after.utf8) { #expect(renames.isEmpty) }
            else {
                let target = renames.first?["to"] as? String ?? ""
                #expect(Array(target.utf8) == Array(after.utf8))
            }
        }
    }

    @Test func defaultTrackNumbersAreNotKeywords() {
        for name in ["Audio 808", "Inst 808", "Audio 42", "Inst 42"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .other)
            #expect(SessionOrganizePlanner.classify(name: name, type: .drummer).group == .drums)
        }
        #expect(SessionOrganizePlanner.classify(name: "808 Bass", type: .audio).group == .bass)
    }

    /// The native strip label is a static text whose AX description is `label`. A lookalike is
    /// the strip's only static text, carrying a type-shaped value under another description.
    private static func addStripText(_ f: Issue965HeldSelectionAssociationTests.Fixture, strip index: Int,
                                     id: Int, description: String, value: String, first: Bool = false) {
        let label = f.builder.element(id)
        f.builder.setRole(label, kAXStaticTextRole as String)
        f.builder.setAttribute(label, kAXDescriptionAttribute as String, description)
        f.builder.setAttribute(label, kAXValueAttribute as String, value)
        f.builder.setChildren(label, [])
        let strip = f.strips[index], children = f.builder.makeAXRuntime().children(strip)
        f.builder.setChildren(strip, first ? [label] + children : children + [label])
    }

    @Test func captureCurrentUsesSameRetainedInspection() async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture()
        let cache = StateCache(), registry = TargetRegistry(), gate = LogicMutationGate()
        let poller = StatePoller(axChannel: f.channel(), cache: cache,
            runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
        let args: [String: Value] = ["capture_current": .bool(true)]
        let response = await LogicProServer.runWithDeadline(tool: "logic_project", command: "organize_plan",
            commandParams: args, mutationGate: gate) {
            await FeatureFlags.withAdr002TargetRefForTests(true) {
                await ProjectDispatcher.handle(command: "organize_plan", params: args,
                    router: ChannelRouter(), cache: cache, targetRegistry: registry,
                    acquireSessionPopulation: { request in
                        let c = try await poller.acquireSessionPopulation(request: request, targetRegistry: registry)
                        var population = c.freshPopulation
                        population?.savedArrangeTypes = Array(repeating: .audio, count: c.tracks.count)
                        return .init(before: c.before, after: c.after, projectEpoch: c.projectEpoch, project: c.project,
                            tracks: c.tracks, tracksFetchedAt: c.tracksFetchedAt, channelStrips: c.channelStrips,
                            mixerFetchedAt: c.mixerFetchedAt, fileTrackCount: c.fileTrackCount,
                            projectFileNotBound: c.projectFileNotBound, requestedProjectMatches: c.requestedProjectMatches,
                            referencesEnabled: c.referencesEnabled, targetSnapshot: c.targetSnapshot, issued: c.issued,
                            projectIssuance: c.projectIssuance, beganAt: c.beganAt, endedAt: c.endedAt,
                            freshPopulation: population, mixerReferences: c.mixerReferences)
                    }, colorReader: .init(document: { nil }, headers: { nil }))
            }
        }
        let body = try #require(sharedJSONObject(sharedToolText(response)))
        let snapshot = try #require(body["snapshot_id"] as? String)
        let again = try await Self.organize(snapshot, overrides: [], cache: cache, registry: registry)
        let steps = try #require(body["steps"] as? NSArray)
        let repeated = try #require(again["steps"] as? NSArray)
        #expect(steps == repeated)
    }

    @Test(arguments: ["snapshot_id", "path", "false", "failure", "cancel"])
    func captureCurrentRejectsAmbiguityAndReportsInspectionFailure(_ fault: String) async throws {
        var args: [String: Value] = ["capture_current": .bool(fault != "false")]
        if ["snapshot_id", "path"].contains(fault) { args[fault] = .string("invalid") }
        let params = args
        let response = await Task {
            if fault == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
            return await ProjectDispatcher.handle(command: "organize_plan", params: params,
                router: ChannelRouter(), cache: StateCache())
        }.value
        let body = try #require(sharedJSONObject(sharedToolText(response)))
        let attempted = try #require(body["write_attempted"] as? Bool)
        #expect(!attempted)
        if ["failure", "cancel"].contains(fault) {
            #expect(body["stage"] as? String == "inspection")
            if fault == "cancel" { #expect(body["error"] as? String == "cancelled") }
        } else { #expect(body["error"] as? String == "invalid_params") }
    }

    private static func organize(_ snapshot: String, overrides: [Value], cache: StateCache,
                                 registry: TargetRegistry) async throws -> [String: Any] {
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await ProjectDispatcher.handle(command: "organize_plan",
                params: ["snapshot_id": .string(snapshot), "overrides": .array(overrides)],
                router: ChannelRouter(), cache: cache, targetRegistry: registry)
        }
        return try #require(sharedJSONObject(sharedToolText(result)))
    }

    /// ORG-01: a track type comes only from a positively identified type control. The header
    /// for strip 0 is protected (Aux); its lookalike must not make the `Kick` override executable.
    @Test(arguments: ["genuine", "none", "lookalike_last", "lookalike_first"])
    func registeredInspectionNeedsIndependentTrackTypeEvidence(labels: String) async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture()
        let cache = StateCache(), registry = TargetRegistry()
        if labels != "none" {
            // The two headers have the same name and the strips are in the opposite order.
            Self.addStripText(f, strip: 1, id: 1_965_981, description: "label", value: "Drummer 2")
            if labels == "genuine" {
                Self.addStripText(f, strip: 0, id: 1_965_980, description: "label", value: "Aux 1")
            } else {
                Self.addStripText(f, strip: 0, id: 1_965_980, description: "readout", value: "Audio 1",
                                  first: labels == "lookalike_first")
            }
        }
        let report = try await Issue965HeldSelectionAssociationTests().inspect(f, cache: cache, registry: registry,
            domains: ["tracks", "strips", "associations"])
        let snapshot = try #require(report["snapshot_id"] as? String)
        let rows = try #require((report["tracks"] as? [String: Any])?["rows"] as? [[String: Any]])
        let refs = rows.compactMap { $0["track_ref"] as? String }
        try #require(refs.count == 2)
        let overrides: [Value] = refs.map { .object(["target_ref": .string($0), "name": .string("Kick")]) }
        let writes = f.selections
        func organize() async throws -> [String: Any] {
            try await Self.organize(snapshot, overrides: overrides, cache: cache, registry: registry)
        }
        let plan = try await organize()
        let steps = try #require(plan["steps"] as? [[String: Any]])
        let renames = steps.filter { $0["kind"] as? String == "rename" }
        #expect(renames.compactMap { $0["target_ref"] as? String } == (labels == "none" ? [] : [refs[0]]))
        if labels != "none" {
            let executable = try #require(renames.first?["executable"] as? Bool)
            #expect(executable)
            let tracks = try #require(plan["tracks"] as? [[String: Any]])
            #expect(tracks.first?["signal"] as? String == "track_type")
            #expect(tracks.first?["group"] as? String == "drums")
            #expect(tracks.last?["excluded"] as? String
                == (labels == "genuine" ? "aux_or_bus_preserved" : "track_type_unverified"))
        }
        #expect(plan["track_coverage"] as? String == "partial")
        let reasons = plan["track_coverage_reasons"] as? [String] ?? []
        #expect(!reasons.isEmpty)
        #expect(plan["moves_withheld"] is String)
        await registry.bumpTopologyGeneration()
        let stale = try await organize()
        #expect(stale["error"] as? String == "stale_snapshot")
        #expect(stale["steps"] == nil)
        #expect(f.selections == writes)
    }

    private static func labelledInspection(navigation: Bool = true) async throws
        -> (f: Issue965HeldSelectionAssociationTests.Fixture, cache: StateCache, registry: TargetRegistry,
            snapshot: String, refs: [String]) {
        let f = try Issue965HeldSelectionAssociationTests.Fixture()
        let cache = StateCache(), registry = TargetRegistry()
        addStripText(f, strip: 0, id: 1_965_980, description: "label", value: "Audio 1")
        addStripText(f, strip: 1, id: 1_965_981, description: "label", value: "Drummer 2")
        let report = try await Issue965HeldSelectionAssociationTests().inspect(f, navigation: navigation, cache: cache,
            registry: registry, domains: ["tracks", "strips", "associations"])
        let snapshot = try #require(report["snapshot_id"] as? String)
        let rows = try #require((report["tracks"] as? [String: Any])?["rows"] as? [[String: Any]])
        return (f, cache, registry, snapshot, rows.compactMap { $0["track_ref"] as? String })
    }

    /// The strip label's AX description and the numbered kinds are localized: each row is one
    /// locale's values of Apple's MAMixer `label` and Logic `Audio`/`Inst` rows (Logic 13.0 7801).
    /// An unshipped description yields no type evidence, so its tracks stay unverified.
    @Test(arguments: [
        ("en", "label", "Audio", "Software Instrument"), ("ko", "레이블", "오디오", "소프트웨어 악기"),
        ("ja", "ラベル", "オーディオ", "ソフトウェア音源"), ("de", "Etikett", "Audio", "Software-Instrument"),
        ("es", "etiqueta", "Audio", "Instrumento software"), ("fr", "étiquette", "Audio", "Instrument logiciel"),
        ("it", "etichetta", "Audio", "Strumento software"), ("pt", "etiqueta", "Áudio", "Instrumento de Software"),
        ("zh_CN", "标签", "音频", "软件乐器"), ("zh_TW", "標籤", "音訊", "軟體樂器"),
        ("en", "label", "Audio", "Inst"), ("ko", "레이블", "오디오", "악기"), ("ja", "ラベル", "オーディオ", "Inst"),
        ("de", "Etikett", "Audio", "Inst."), ("es", "etiqueta", "Audio", "Inst"),
        ("fr", "étiquette", "Audio", "Instr"), ("it", "etichetta", "Audio", "Strum."),
        ("pt", "etiqueta", "Áudio", "Instrumento"), ("zh_CN", "标签", "音频", "乐器"),
        ("zh_TW", "標籤", "音訊", "樂器"), ("unshipped", "Beschriftung", "Audio", "Inst"),
    ])
    func localizedStripLabelsTypeTracksInEveryShippedLocale(
        locale: String, description: String, audio: String, instrument: String
    ) async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture()
        let cache = StateCache(), registry = TargetRegistry()
        Self.addStripText(f, strip: 0, id: 1_965_980, description: description, value: "\(audio) 1")
        Self.addStripText(f, strip: 1, id: 1_965_981, description: description, value: "\(instrument) 76")
        let report = try await Issue965HeldSelectionAssociationTests().inspect(f, cache: cache, registry: registry,
            domains: ["tracks", "strips", "associations"])
        let snapshot = try #require(report["snapshot_id"] as? String)
        let rows = try #require((report["tracks"] as? [String: Any])?["rows"] as? [[String: Any]])
        let refs = rows.compactMap { $0["track_ref"] as? String }
        try #require(refs.count == 2)
        let overrides: [Value] = refs.map { .object(["target_ref": .string($0), "name": .string("Kick")]) }
        let plan = try await Self.organize(snapshot, overrides: overrides, cache: cache, registry: registry)
        let tracks = try #require(plan["tracks"] as? [[String: Any]], "\(locale)")
        let renames = (plan["steps"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "rename" }
        if locale == "unshipped" {
            #expect(tracks.allSatisfy { $0["excluded"] as? String == "track_type_unverified" })
            #expect(renames.isEmpty)
        } else {
            #expect(tracks.allSatisfy { $0["excluded"] == nil }, "\(locale)")
            #expect(Set(renames.compactMap { $0["target_ref"] as? String }) == Set(refs), "\(locale)")
            #expect(renames.allSatisfy { $0["executable"] as? Bool == true }, "\(locale)")
        }
    }

    /// Live L1Org35b: Logic left keyboard focus on the Mixer's own group, so the association
    /// entry refused and every track stayed unverified. Focus is not a user precondition: a
    /// strip, the Mixer group or the rail each admit the owned association, in sessions of 35
    /// and 60 tracks of mixed types, in English and Korean, and the plan has executable steps.
    @Test(arguments: [("strip", 35, "en"), ("strip", 60, "ko"), ("rail", 35, "ko"), ("rail", 35, "en"),
                      ("rail", 60, "en")])
    func everyPassiveFocusYieldsAPlanForALargeMixedSession(focus: String, tracks: Int, locale: String) async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(trackCount: tracks)
        let kinds = locale == "ko" ? ["오디오", "악기", "Aux", "Drummer"] : ["Audio", "Inst", "Aux", "Drummer"]
        for index in f.strips.indices {
            Self.addStripText(f, strip: index, id: 1_993_000 + index, description: locale == "ko" ? "레이블" : "label",
                              value: "\(kinds[index % kinds.count]) \(index + 1)")
        }
        let initialSelected = f.strips[1]
        switch focus {
        case "mixer":
            f.selectionKeepsPassiveMixerFocus = true
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.mixer)
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [initialSelected])
        case "rail":
            f.selectionKeepsPassiveRailFocus = true
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [initialSelected])
        default: break
        }
        if focus != "strip" {
            // A passive container is not a text surface: its value is not settable and its
            // text attributes are definitively absent, as on Logic.
            let container = focus == "mixer" ? f.mixer : f.rail
            f.builder.setAttributeSettable(container, kAXValueAttribute as String, false)
            f.routingReadResult = { element, attribute in
                if CFEqual(element, container), [kAXValueAttribute, kAXSelectedTextAttribute,
                    kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                    .map({ $0 as String }).contains(attribute) {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return nil
            }
        }
        let cache = StateCache(), registry = TargetRegistry()
        let report = try await Issue965HeldSelectionAssociationTests().inspect(f, cache: cache, registry: registry,
            domains: ["tracks", "strips", "associations"])
        let snapshot = try #require(report["snapshot_id"] as? String, "\(report)")
        let rows = try #require((report["tracks"] as? [String: Any])?["rows"] as? [[String: Any]])
        let refs = rows.compactMap { $0["track_ref"] as? String }
        #expect(refs.count == tracks)
        let associations = (report["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(associations.count == tracks, "\(focus) \(tracks) \(locale)")
        let overrides: [Value] = refs.map { .object(["target_ref": .string($0), "name": .string("Kick")]) }
        let plan = try await Self.organize(snapshot, overrides: overrides, cache: cache, registry: registry)
        let planned = try #require(plan["tracks"] as? [[String: Any]], "\(plan)")
        let eligible = planned.filter { $0["excluded"] == nil }
        // Aux strips are preserved; audio, instrument and drummer strips are eligible.
        #expect(eligible.count == f.strips.indices.filter { $0 % 4 != 2 }.count, "\(focus) \(tracks) \(locale)")
        #expect(planned.allSatisfy { ($0["excluded"] as? String) != "track_type_unverified" })
        let renames = (plan["steps"] as? [[String: Any]] ?? []).filter {
            $0["kind"] as? String == "rename" && $0["executable"] as? Bool == true
        }
        #expect(renames.count == eligible.count && !renames.isEmpty)
        let finalFocus = try #require(f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String))
        let originalFocus = focus == "mixer" ? f.mixer : focus == "rail" ? f.rail : initialSelected
        let restored = CFEqual(finalFocus as AnyObject, originalFocus)
        #expect(restored, "the original focus is restored")
    }

    /// Live L1Org35h: with keyboard focus on the Mixer's group (or its enclosing group), an
    /// admitted association moved the selection 0 -> 7 and could not restore it. Until that
    /// inverse is proven, such a focus is refused before any selection or focus write: the
    /// user's selection and focus are untouched and the tracks stay unverified.
    @Test(arguments: ["mixer", "mixer_parent"])
    func aMixerGroupFocusRefusesBeforeChangingSelection(focus: String) async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(trackCount: 35)
        for index in f.strips.indices {
            Self.addStripText(f, strip: index, id: 1_993_000 + index, description: "레이블",
                              value: "\(["오디오", "악기", "Aux", "Drummer"][index % 4]) \(index + 1)")
        }
        var container = f.mixer
        if focus == "mixer_parent" {
            let group = f.builder.element(1_994_000)
            f.builder.setRole(group, kAXGroupRole as String)
            f.builder.setAttribute(group, kAXDescriptionAttribute as String, "믹서")
            f.builder.setChildren(group, [f.mixer])
            let siblings = f.builder.makeAXRuntime().children(f.window).map { CFEqual($0, f.mixer) ? group : $0 }
            f.builder.setChildren(f.window, siblings)
            container = group
        }
        f.selectionKeepsPassiveMixerFocus = true
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, container)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(container, kAXValueAttribute as String, false)
        let cache = StateCache(), registry = TargetRegistry()
        let report = try await Issue965HeldSelectionAssociationTests().inspect(f, cache: cache, registry: registry,
            domains: ["tracks", "strips", "associations"])
        #expect(f.selections.isEmpty, "no rail selection write")
        #expect(f.mixerSelectionWrites.isEmpty, "no Mixer selection write")
        let selected = f.headers.map { f.builder.attributeValue($0, kAXSelectedAttribute as String) as? Bool }
        let originalSelectionKept = selected == [true] + Array(repeating: false, count: f.headers.count - 1)
        #expect(originalSelectionKept)
        let finalFocus = try #require(f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String))
        let unchanged = CFEqual(finalFocus as AnyObject, container)
        #expect(unchanged, "focus untouched")
        let associations = (report["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(associations.isEmpty)
    }

    /// REG-01: type evidence needs an owned association, which needs navigation. A
    /// navigation-free inspection is refused with that requirement instead of a plan that
    /// can only exclude every track, and the listing states the same requirement.
    @Test func navigationFreeInspectionIsRefusedWithItsRequirement() async throws {
        let s = try await Self.labelledInspection(navigation: false)
        let plan = try await Self.organize(s.snapshot, overrides: [], cache: s.cache, registry: s.registry)
        #expect(plan["state"] as? String == "C")
        #expect(plan["error"] as? String == "invalid_params")
        let hint = try #require(plan["hint"] as? String)
        #expect(hint.contains("allow_ui_navigation true"))
        #expect(plan["steps"] == nil && plan["tracks"] == nil)
        let wrote = try #require(plan["write_attempted"] as? Bool)
        #expect(!wrote)
        let description = ProjectDispatcher.tool.description ?? ""
        let organizeDocs = try #require(description.range(of: "organize_plan -> {")).upperBound
        #expect(description[organizeDocs...].contains("allow_ui_navigation: true"))
    }

    /// REG-02 negative control: the same population in another order is a genuine reorder.
    @Test func aLiveReorderOfEligibleTracksRefusesThePlan() async throws {
        let s = try await Self.labelledInspection()
        let current = try await Self.organize(s.snapshot, overrides: [], cache: s.cache, registry: s.registry)
        #expect(current["error"] == nil)
        let tracks = try #require(current["tracks"] as? [[String: Any]])
        #expect(tracks.count == 2 && tracks.allSatisfy { $0["excluded"] == nil })
        s.f.builder.setChildren(s.f.rail, Array(s.f.headers.reversed()))
        let reordered = try await Self.organize(s.snapshot, overrides: [], cache: s.cache, registry: s.registry)
        #expect(reordered["error"] as? String == "stale_snapshot")
        #expect(reordered["steps"] == nil)
    }

    /// REG-03: organize reads live bindings, so it takes the same observation gate. While
    /// another inspection owns Logic with a temporarily exposed row, organize does not read;
    /// once that inspection has restored the rail, the binding it would have retired is intact.
    @Test func organizeWaitsForAConcurrentInspectionsExposure() async throws {
        let s = try await Self.labelledInspection()
        let ref = try #require(s.refs.first)
        let params: [String: Value] = ["snapshot_id": .string(s.snapshot),
            "overrides": .array([.object(["target_ref": .string(ref), "name": .string("Kick")])])]
        let gate = LogicMutationGate()
        func organize() async throws -> [String: Any] {
            let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "organize_plan",
                commandParams: params, mutationGate: gate) {
                await FeatureFlags.withAdr002TargetRefForTests(true) {
                    await ProjectDispatcher.handle(command: "organize_plan", params: params,
                        router: ChannelRouter(), cache: s.cache, targetRegistry: s.registry)
                }
            }
            return try #require(sharedJSONObject(sharedToolText(result)))
        }
        let hidden = s.f.builder.element(1_965_990)
        s.f.builder.setRole(hidden, kAXLayoutItemRole as String)
        s.f.builder.setAttribute(hidden, kAXTitleAttribute as String, "Hidden")
        s.f.builder.setAttribute(hidden, kAXSelectedAttribute as String, false)
        s.f.builder.setChildren(hidden, [])
        let inspection = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        s.f.builder.setChildren(s.f.rail, [s.f.headers[0], hidden, s.f.headers[1]])
        let during = try await organize()
        #expect(during["error"] as? String == "mutating_operation_in_progress")
        #expect(gate.stillOwns(inspection))
        s.f.builder.setChildren(s.f.rail, s.f.headers)
        gate.release(inspection)
        let after = try await organize()
        #expect(after["error"] == nil)
        let renames = (after["steps"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "rename" }
        #expect(renames.compactMap { $0["target_ref"] as? String } == [ref])
        let executable = try #require(renames.first?["executable"] as? Bool)
        #expect(executable)
    }

    @Test("a rename the writer would refuse is not executable")
    func refusedRename() throws {
        let long = String(repeating: "가", count: 171)
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: [input(0, "Vox")],
            overrides: [.init(targetRef: "trk_0", group: nil, name: long)])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        let rename = try #require(steps.first { $0["kind"] as? String == "rename" })
        let executable = try #require(rename["executable"] as? Bool)
        #expect(!executable)
    }

    @Test func snapshotRemovalCauses() async throws {
        final class Clock: @unchecked Sendable { var instant = ContinuousClock.now }
        let clock = Clock()
        let cache = StateCache(sessionCaptureNow: { clock.instant })
        let registry = TargetRegistry()
        func reason(_ id: String) async throws -> String? {
            let result = try await Self.organize(id, overrides: [], cache: cache, registry: registry)
            #expect(result["error"] as? String == "stale_snapshot")
            let attempted = try #require(result["write_attempted"] as? Bool)
            #expect(!attempted)
            return result["snapshot_reason"] as? String
        }
        #expect(try await reason("missing") == "unbound")
        let path = "/tmp/Organize.logicx"
        await cache.updateProject(ProjectInfo(name: "Organize", filePath: path))
        let epoch = await cache.auditSnapshot().projectEpoch
        #expect(try await reason("missing") == "unknown")
        for i in 0...StateCache.sessionCaptureLimit {
            let stored = await cache.storeSessionReport(id: "s\(i)", json: "{}", capturedEpoch: epoch, capturedPath: path)
            #expect(stored == .retained)
        }
        #expect(try await reason("s0") == "evicted")
        clock.instant = clock.instant.advanced(by: StateCache.sessionCaptureLifetime)
        #expect(await cache.retainedSessionReport(id: "s1") == nil)
        #expect(try await reason("s1") == "expired")
        _ = await cache.storeSessionReport(id: "other", json: "{}", capturedEpoch: epoch, capturedPath: path)
        await cache.updateProject(ProjectInfo(name: "Next", filePath: "/tmp/Next.logicx"))
        #expect(try await reason("other") == "no_longer_current")
    }

    @Test(arguments: ["association_selection_unverified", "association_wrong_owner", ""])
    func retainedAssociationFailureNamesTracks(reason: String) async throws {
        let cache = StateCache()
        let project = ProjectInfo(name: "Mixed", filePath: "/tmp/Mixed.logicx")
        await cache.updateProject(project)
        await cache.updateDocumentState(true)
        let epoch = await cache.auditSnapshot().projectEpoch
        let boundary = await cache.captureBoundary(watching: SessionPopulationObservation.watchedSections)
        let tracks = (0..<30).map { TrackState(id: $0, name: "Track \($0)", type: .audio, isStackHeader: false) }
        let now = Date()
        var population = SessionPopulationObservation.FreshPopulation(project: project, tracks: tracks,
            strips: [], fileTrackCount: 30, beganAt: now, endedAt: now, stable: reason.isEmpty)
        if !reason.isEmpty { population.uiEffects.reason = reason }
        if reason == "association_selection_unverified" {
            population.uiEffects.restoration = "restored"
        }
        let capture = SessionPopulationObservation.Capture(before: boundary, after: boundary, projectEpoch: epoch,
            project: project, tracks: tracks, tracksFetchedAt: now, channelStrips: [], mixerFetchedAt: now,
            fileTrackCount: 30, projectFileNotBound: false, requestedProjectMatches: nil, referencesEnabled: false,
            targetSnapshot: nil, issued: nil, projectIssuance: nil, beganAt: now, endedAt: now, freshPopulation: population)
        let stored = await cache.storeSessionReport(id: capture.captureID, json: "{}", capturedEpoch: epoch,
            capturedPath: project.filePath, capture: capture,
            request: .init(domains: [.tracks, .strips, .associations], allowUINavigation: true))
        #expect(stored == .retained)
        let result = try await Self.organize(capture.captureID, overrides: [], cache: cache, registry: TargetRegistry())
        #expect(result["error"] as? String == "incomplete_inventory")
        #expect(result["reason"] as? String == "incomplete_associations")
        #expect(result["missing_track_indices"] as? [Int] == Array(0..<30))
        if !reason.isEmpty { #expect(result["association_reason"] as? String == reason) }
        let attempted = try #require(result["write_attempted"] as? Bool)
        #expect(!attempted)
    }

    @Test func retentionFailureDistinguishesProjectAndSize() async {
        let cache = StateCache()
        let path = "/tmp/Organize.logicx"
        await cache.updateProject(ProjectInfo(name: "Organize", filePath: path))
        let epoch = await cache.auditSnapshot().projectEpoch
        let oversized = String(repeating: "x", count: StateCache.sessionCaptureByteLimit + 1)
        let size = await cache.storeSessionReport(id: "s", json: oversized, capturedEpoch: epoch, capturedPath: path)
        #expect(size == .reportTooLarge)
        let other = await cache.storeSessionReport(id: "s", json: "{}", capturedEpoch: epoch, capturedPath: "/tmp/Other.logicx")
        #expect(other == .pathChanged)
        await cache.advanceProjectEpoch()
        let stale = await cache.storeSessionReport(id: "s", json: "{}", capturedEpoch: epoch, capturedPath: path)
        #expect(stale == .epochChanged)
        #expect(await cache.retainedSessionReport(id: "s") == nil)
    }

    @Test func cancelledJournalAccountsForEntirePlan() throws {
        let rename = SagaStep(operationID: .tracksRename, targetRef: nil, params: ["name": .string("Lead")],
                              expectedInverse: .init(operationID: .tracksRename, valueParameter: "name"))
        let plan = SagaPlan(steps: [rename, rename, rename], idempotencyKey: "test", canonicalPlanID: "p",
                            canonicalDigest: "d", canonicalStepIDs: ["first", "second", "third"])
        let record = CompensationJournalRecord(stepIndex: 0, beforeState: nil, writeBoundaryCrossed: true,
            compensationEvidence: .init(disposition: .verified, executionResult: nil, readback: nil))
        let outcome = SagaOutcome(idempotencyKey: "test", state: .fullyCompensated, complete: false,
                                  journal: [record, .init(stepIndex: 1, beforeState: nil)], stateHistory: [.running, .fullyCompensated], preflightIssues: [])
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome)
        let body = try #require(sharedJSONObject(SagaWire.duplicateOutcome(stored).body))
        let statuses = try #require(body["step_status"] as? [[String: String]])
        #expect(statuses == [["id": "first", "status": "recovered"], ["id": "second", "status": "not_run"],
                             ["id": "third", "status": "not_run"]])
    }

    @Test func matchingColorsAloneOfferNoApply() throws {
        var plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: [input(0, "Kick")], overrides: [])
        var steps = try #require(plan["steps"] as? [[String: Any]])
        try #require(steps.count == 1)
        #expect(!SessionOrganizePlanner.isColorKeep(steps[0]))
        steps[0]["before"] = 77
        steps[0]["after"] = 77
        steps.removeAll(where: SessionOrganizePlanner.isColorKeep)
        plan["steps"] = steps
        SessionOrganizePlanner.preview(&plan, changesOnly: true, expires: 599)
        #expect(steps.isEmpty)
        #expect(plan["execution_mode"] as? String == "no_changes")
        #expect(plan["apply"] == nil)
        #expect((plan["summary"] as? [String: Int])?["kept"] == 1)
        #expect((plan["tracks"] as? [[String: Any]])?.count == 0)
    }

    @Test func previewCountsEachChangedTrackOnceAndExplainsTheRest() throws {
        var conflict = input(4, "Take")
        conflict.evidence = [.init(signal: "patch", value: "Bass", group: .bass, sure: true),
                             .init(signal: "instrument", value: "Piano", group: .keys, sure: true)]
        var plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "Audio 1"), input(1, "Kick.wav"), input(2, "Aux", .aux), input(3, "Bass"), conflict],
            overrides: [])
        plan["steps"] = (plan["steps"] as? [[String: Any]])?.filter { $0["target_ref"] as? String == "trk_1" }
        SessionOrganizePlanner.preview(&plan, changesOnly: false, expires: 588)
        let rows = try #require(plan["tracks"] as? [[String: Any]])
        #expect(rows.first?["track_ref"] as? String == "trk_1")
        #expect(rows.compactMap { $0["left_alone"] as? String } ==
            ["no sign of a kind", "aux_or_bus_preserved", "already right", "signs disagree"])
        #expect(plan["summary"] as? [String: Int] == ["tracks": 5, "changed": 1, "kept": 2,
            "unclassified": 2, "blocked": 0, "new_stacks": 0, "new_buses": 0])
        #expect(plan["expires_in_seconds"] as? Int == 588)
        SessionOrganizePlanner.preview(&plan, changesOnly: true, expires: 587)
        #expect((plan["tracks"] as? [[String: Any]])?.count == 1)
    }

    @Test func alreadyCleanNamingPlanDoesNotRequireAnApply() async throws {
        let f = try await Self.labelledInspection()
        let args: [String: Value] = ["snapshot_id": .string(f.snapshot), "steps": .array([.string("name")])]
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await ProjectDispatcher.handle(command: "organize_plan", params: args, router: ChannelRouter(),
                                           cache: f.cache, targetRegistry: f.registry)
        }
        let reply = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(reply["apply"] == nil)
        #expect((reply["summary"] as? [String: Int])?["changed"] == 0)
        #expect(reply["execution_mode"] as? String == "no_changes")
        let steps = try #require(reply["steps"] as? [Any])
        #expect(steps.isEmpty)
        let wrote = try #require(reply["write_attempted"] as? Bool)
        #expect(!wrote)
    }

    @Test func unknownTypeLeavesPeersEligible() throws {
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "project",
            inputs: [input(0, "Kick_01.wav"), input(1, "Track 2", .unknown)], overrides: [])
        #expect(SessionOrganizePlanner.namingFailure(plan) == nil)
        let rows = try #require(plan["tracks"] as? [[String: Any]])
        #expect(rows.last?["excluded"] as? String == "track_type_unverified")
    }

    @Test func savedTypesUseTheJoinedChannelInsteadOfDisplayNames() throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".logicx")
        defer { try? FileManager.default.removeItem(at: bundle) }
        try SavedTrackRailTests.writeBundle(at: bundle, names: ["Inst 8", "Aux 1"])
        let file = try OfflineProjectEditor.projectDataURL(bundle)
        let data = try LogicProjectData(bytes: Array(Data(contentsOf: file)))
        let rail = try #require(SavedTrackRail.decoded(in: data))
        #expect(rail.names == ["Inst 8", "Aux 1"])
        #expect(rail.types == [.audio, .audio])
    }

    @Test func reducedInspectionReadsBoundNamesWithoutSlotEvidence() throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture()
        let strips = try #require(AccessibilityChannel.readChannelStrips(from: f.strips, runtime: f.logic(),
            window: f.window, mixer: f.mixer, readingPlugins: false, readingRouting: false,
            readingScalarHelp: false, namesOnly: true, stoppingWhen: { false }))
        #expect(strips.count == f.strips.count)
        #expect(strips.allSatisfy { $0.name == "Duplicate" && $0.physicalBinding != nil &&
            $0.pluginsSource == nil && $0.sendEvidence == nil })
        let extra = f.builder.element(1_688_877)
        f.builder.setRole(extra, kAXTextFieldRole as String)
        f.builder.setAttribute(extra, kAXDescriptionAttribute as String, "Name")
        f.builder.setAttribute(extra, kAXValueAttribute as String, "Different")
        f.builder.setChildren(f.strips[0], [extra, f.builder.element(f.nameFieldID(0))])
        let read = try AXPluginInstanceIdentity.stripNameResult(f.strips[0], runtime: f.logic().ax, batching: true).get()
        #expect(read == nil)
    }

    @Test func copyKeepsCustomColorsWhenOnlyOrderChanges() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        var data = try LogicProjectData(bytes: OfflineOrganizeTests.projectBytes(["Bass", "Kick", "Snare"]))
        try data.setTrackColour("Audio 2", 11)
        try data.setTrackColour("Audio 3", 45)
        let file = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: data.bytes)
        var preview = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p",
            inputs: [input(0, "Bass"), input(1, "Kick"), input(2, "Snare")], overrides: [])
        preview["requested_steps"] = ["order", "color"]
        preview["group_colors"] = ["drums": 11]
        preview["steps"] = (preview["steps"] as? [[String: Any]])?.filter { $0["kind"] as? String == "move" }
        let call = try SessionOrganizePlanner.copyCall(plan: preview, path: file.path, digest: OfflineOrganize.sha256(data.bytes),
            retainedColors: [["target_ref": "trk_2", "color": 45]])
        let options = try #require(call["organize_plan"] as? [String: Any])
        let value = try JSONDecoder().decode(Value.self, from: JSONSerialization.data(withJSONObject: options))
        let destination = try #require(call["destination"] as? String)
        let request = try OfflineOrganize.request(source: file.path, destination: destination, applying: value)
        let result = try #require(request.organize?.result)
        #expect(result.prefix(2).compactMap(\.color) == [11, 45])
    }

    @Test func copyRequestBindsThePreviewOrderAndOriginalFile() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let bytes = OfflineOrganizeTests.projectBytes(["Bass", "Kick_01.wav"])
        let file = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: bytes)
        let preview = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: "p",
            inputs: [input(0, "Bass"), input(1, "Kick_01.wav")], overrides: [])
        let call = try SessionOrganizePlanner.copyCall(plan: preview, path: file.path, digest: OfflineOrganize.sha256(bytes))
        let options = try #require(call["organize_plan"] as? [String: Any])
        #expect(options["order"] as? [String] == ["Audio 2", "Audio 1"])
        let encoded = try JSONSerialization.data(withJSONObject: options)
        let value = try JSONDecoder().decode(Value.self, from: encoded)
        let destination = try #require(call["destination"] as? String)
        let request = try OfflineOrganize.request(source: file.path, destination: destination, applying: value)
        #expect(request.organize?.result.map(\.name) == ["Kick 01", "Bass"])
        #expect(throws: LogicProjectData.Failure.self) {
            try SessionOrganizePlanner.copyCall(plan: preview, path: file.path, digest: "changed")
        }
    }

    @Test func shortenedMixerNameNeedsFullCorroboration() {
        let full = "Deluxe Classic"
        #expect(ExactTrackNameAdapter.displayedName("Delux...lassic", matches: full, aliases: { [full] }))
        #expect(ExactTrackNameAdapter.displayedName("Delux…lassic", matches: full, aliases: { [full] }))
        #expect(!ExactTrackNameAdapter.displayedName("Delux...lassic", matches: full, aliases: { ["Deluxe Plastic"] }))
        #expect(!ExactTrackNameAdapter.displayedName("Other...lassic", matches: full, aliases: { [full] }))
        #expect(!ExactTrackNameAdapter.displayedName("...", matches: full, aliases: { [full] }))
    }

    private func colorBatchFixture(fourTracks: Bool = false, count: Int? = nil) async throws -> (Issue965HeldSelectionAssociationTests.Fixture,
        SessionPopulationObservation.Capture, ExactTrackNameAdapter.OrderedBatch) {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(fourTracks: fourTracks, trackCount: count)
        let names = count.map { n in (0..<n).map { "Original \($0)" } } ?? ["Kick", "Duplicate", "Bass", "Vox"]
        for i in f.headers.indices {
            f.builder.setAttribute(f.headers[i], kAXTitleAttribute as String, names[i])
            f.builder.setAttribute(f.builder.element(f.nameFieldID(i)), kAXValueAttribute as String, names[i])
        }
        let cache = StateCache()
        let boundary = await cache.captureBoundary(watching: SessionPopulationObservation.watchedSections)
        let now = Date(), document = f.bundle.absoluteString
        let project = ProjectInfo(name: "Session", filePath: f.bundle.path)
        let pairs = f.headers.indices.map { i in
            AccessibilityChannel.HeldSelectionAssociation.Pair(track: .init(window: f.window,
                header: f.headers[i], document: document, runtime: f.logic(), observedStackHeader: false,
                observedHeaders: f.headers), strip: .init(window: f.window, mixer: f.mixer, strip: f.strips[i],
                document: document), source: "held_unique_order_selected_child")
        }
        let tracks = pairs.indices.map { i -> TrackState in
            var row = TrackState(id: i, name: names[i], type: .audio, isStackHeader: false)
            row.physicalBinding = pairs[i].track
            return row
        }
        let strips = pairs.indices.map { i -> ChannelStripState in
            var row = ChannelStripState(trackIndex: i)
            row.name = names[i]
            row.physicalBinding = pairs[i].strip
            return row
        }
        var fresh = SessionPopulationObservation.FreshPopulation(project: project, tracks: tracks, strips: strips,
            fileTrackCount: tracks.count, beganAt: now, endedAt: now, stable: true)
        fresh.selectionAssociations = pairs
        let capture = SessionPopulationObservation.Capture(before: boundary, after: boundary, projectEpoch: 0,
            project: project, tracks: tracks, tracksFetchedAt: now, channelStrips: strips, mixerFetchedAt: now,
            fileTrackCount: tracks.count, projectFileNotBound: false, requestedProjectMatches: nil,
            referencesEnabled: false, targetSnapshot: nil, issued: nil, projectIssuance: nil,
            beganAt: now, endedAt: now, freshPopulation: fresh)
        let batch = try #require(ExactTrackNameAdapter.OrderedBatch(capture))
        return (f, capture, batch)
    }

    // Use the real compensation loop with a fake native surface. Sort in
    // either direction discards every element, including the unchanged peer.
    private final class RedrawnPlan: SagaStepExecutor, @unchecked Sendable {
        let f: Issue965HeldSelectionAssociationTests.Fixture
        let capture: SessionPopulationObservation.Capture
        var batch: ExactTrackNameAdapter.OrderedBatch?
        let changed: Bool
        var headers: [AXUIElement]
        var fields: [AXUIElement]
        var names: [String]
        var written: [Int: (track: String, strip: String)] = [:]
        var inverseWrites: [Int] = []
        var color: Value = .int(1)
        var order: [Int]
        var refusalCheck: String?
        var redrawReason: String?
        var redrawAtRefusal = false
        var redrawHeaders = false
        var pendingRenewal = false

        init(_ f: Issue965HeldSelectionAssociationTests.Fixture, _ capture: SessionPopulationObservation.Capture,
             _ batch: ExactTrackNameAdapter.OrderedBatch, changed: Bool) {
            self.f = f
            self.capture = capture
            self.batch = batch
            self.changed = changed
            headers = f.headers
            fields = f.headers.indices.map { f.builder.element(f.nameFieldID($0)) }
            names = capture.tracks.map(\.name)
            order = Array(capture.tracks.indices)
        }

        func redraw(restoring: Bool) {
            order = Array(names.indices)
            if !restoring { order.swapAt(0, 2) }
            let base = restoring ? 1_688_810 : 1_687_710
            let replacing = !redrawAtRefusal || redrawHeaders
            if redrawHeaders { headers[1] = f.builder.element(base + 1) }
            else if replacing { headers = order.map { f.builder.element(base + $0) } }
            fields = order.map { f.builder.element(base + 100 + $0) }
            let strips = order.map { f.builder.element(base + 200 + $0) }
            for (i, row) in order.enumerated() {
                if replacing {
                    f.builder.setRole(headers[i], kAXLayoutItemRole as String)
                    f.builder.setAttribute(headers[i], kAXTitleAttribute as String,
                        restoring && changed && row == 1 ? "Other" : names[row])
                    f.builder.setChildren(headers[i], [])
                }
                f.builder.setAttribute(headers[i], kAXSelectedAttribute as String, row == (redrawAtRefusal ? 27 : 0))
                f.builder.setRole(strips[i], kAXLayoutItemRole as String)
                f.builder.setRole(fields[i], kAXTextFieldRole as String)
                f.builder.setAttribute(fields[i], kAXDescriptionAttribute as String, "Name")
                f.builder.setAttribute(fields[i], kAXValueAttribute as String,
                    !replacing && changed && row == 1 ? "Other" : names[row])
                f.builder.setChildren(strips[i], [fields[i]])
            }
            f.builder.setChildren(f.rail, headers)
            f.builder.setChildren(f.mixer, strips)
            let selected = redrawAtRefusal ? 27 : 0
            f.builder.setAttribute(f.rail, kAXSelectedChildrenAttribute as String, [headers[selected]])
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [strips[selected]])
            if restoring && !redrawAtRefusal { renew() }
        }

        func renew() {
            batch = batch?.renewed(capture, restoredHeaders: headers, written: written,
                                    onRefusal: { self.refusalCheck = $0 })
        }

        func run(_ step: SagaStep) async -> StepResult {
            switch step.operationID {
            case .tracksSetColorVerified:
                color = step.params["color"] ?? .null
                if color == .int(9) { batch = batch?.renewed(capture) }
            case .tracksRename:
                guard let i = step.targetRef.flatMap({ Int($0.rawValue) }),
                      let name = step.params["name"]?.stringValue, let batch, batch.holds(batch.pairs[i])
                else { return .init(state: .stateC, writeBoundaryCrossed: false, detail: "lost") }
                if name == capture.tracks[i].name { inverseWrites.append(i) }
                else { written[i] = (name, name) }
                names[i] = name
                f.builder.setAttribute(headers[i], kAXTitleAttribute as String, name)
                f.builder.setAttribute(fields[i], kAXValueAttribute as String, name)
            case .tracksSortVerified:
                redraw(restoring: step.params["expected_order"] == .string(String(describing: Array(names.indices))))
            default:
                if redrawAtRefusal {
                    redraw(restoring: true)
                    redrawReason = batch?.redrawCheck()
                    pendingRenewal = true
                }
                return .init(state: .stateC, writeBoundaryCrossed: false, detail: "folder refused")
            }
            return .init(state: .stateA, writeBoundaryCrossed: true, detail: "applied")
        }

        func readState(_ step: SagaStep) async -> ObservedState? {
            let value: Value
            switch step.operationID {
            case .tracksSetColorVerified: value = color
            case .tracksSortVerified: value = .string(String(describing: order))
            case .tracksRename:
                if pendingRenewal, batch?.redrawCheck() != nil {
                    pendingRenewal = false
                    renew()
                }
                guard let batch, let i = step.targetRef.flatMap({ Int($0.rawValue) }),
                      batch.holds(batch.pairs[i]), batch.headerMatches(batch.pairs[i], allowed: [names[i]])
                else { return nil }
                value = .string(names[i])
            default: value = .bool(false)
            }
            return .init(value: value, evidence: "fixture")
        }
    }

    @Test(arguments: [false, true])
    func failedFolderAfterThreeNamesAndSort(changedRow: Bool) async throws {
        let (f, capture, batch) = try await colorBatchFixture(fourTracks: true)
        let surface = RedrawnPlan(f, capture, batch, changed: changedRow)
        try await compensateFolder(surface, changedRow: changedRow)
    }

    @Test(arguments: ["strips", "headers", "foreign", "sort60"])
    func refusedStackAfterRedraw(_ mode: String) async throws {
        let count = mode == "sort60" ? 60 : 30
        let (f, capture, batch) = try await colorBatchFixture(count: count)
        let surface = RedrawnPlan(f, capture, batch, changed: mode == "foreign")
        surface.redrawAtRefusal = mode != "sort60"
        surface.redrawHeaders = mode == "headers"
        try await compensateFolder(surface, changedRow: mode == "foreign")
        if mode != "sort60" { #expect(surface.redrawReason == (mode == "headers" ? "header_order" : "strip_position")) }
    }

    private func compensateFolder(_ surface: RedrawnPlan, changedRow: Bool) async throws {
        let capture = surface.capture
        func step(_ operation: OperationID, _ row: Int, _ key: String, _ value: Value) -> SagaStep {
            .init(operationID: operation, targetRef: .init(rawValue: String(row)), params: [key: value],
                  expectedInverse: .init(operationID: operation, valueParameter: key))
        }
        let original = surface.order
        let count = surface.redrawAtRefusal ? 22 : (original.count == 4 ? 3 : original.count)
        var steps = [step(.tracksSetColorVerified, 0, "color", .int(9))]
        for i in 0..<count {
            let name = count == 3 ? ["C", "B", "A"][i] : "New \(i)"
            steps.append(step(.tracksRename, i, "name", .string(name)))
        }
        if !surface.redrawAtRefusal {
            var sorted = original
            sorted.swapAt(0, 2)
            steps.append(step(.tracksSortVerified, 0, "expected_order", .string(String(describing: sorted))))
        }
        steps.append(step(.tracksStack, 2, "grouped", .bool(true)))
        let plan = SagaPlan(steps: steps, idempotencyKey: "folder", canonicalPlanID: "p", canonicalDigest: "d")
        var journal: [CompensationJournalRecord] = []
        for (i, forward) in steps.enumerated() {
            let before = try #require(await surface.readState(forward))
            let result = await surface.run(forward)
            let after = try #require(await surface.readState(forward))
            let key = forward.expectedInverse.valueParameter
            let inverse = SagaStep(operationID: forward.operationID, targetRef: forward.targetRef,
                params: [key: before.value], expectedInverse: forward.expectedInverse)
            #expect(result.state == (i == steps.count - 1 ? .stateC : .stateA))
            journal.append(.init(stepIndex: i, beforeState: before, writeBoundaryCrossed: result.writeBoundaryCrossed,
                executionResult: result, verificationEvidence: .init(disposition: result.writeBoundaryCrossed ? .applied : .notApplied,
                    readback: after), inverseOperation: inverse))
        }
        let saga = MutationSaga(targetRegistry: TargetRegistry(), enabled: true, routeAvailable: { _ in true })
        let outcome = await saga.cancel(outcome: .init(idempotencyKey: plan.idempotencyKey, state: .running,
            complete: false, journal: journal, stateHistory: [.running], preflightIssues: []), executor: surface)
        var body = try #require(sharedJSONObject(SagaWire.storedOutcome(plan: plan, outcome: outcome).body))
        #expect(surface.order == original)
        #expect(surface.color == .int(1))
        if changedRow {
            let check = try #require(surface.refusalCheck)
            #expect(check == (surface.redrawAtRefusal ? "strip name at 1" : "header name at 1"))
            let code = check.replacingOccurrences(of: " ", with: "_")
            ApprovedSessionRepair.includeCompensationChecks([count: code, 0: "color_digest"], in: &body)
            let rows = try #require(body["steps"] as? [[String: Any]])
            let inverse = try #require(rows.first { $0["step_index"] as? Int == count }?["compensation"] as? [String: Any])
            #expect(inverse["check"] as? String == code)
            #expect((rows[0]["compensation"] as? [String: Any])?["check"] == nil)
            #expect(surface.inverseWrites.isEmpty)
            #expect(outcome.journal[1...count].allSatisfy { $0.compensationEvidence?.disposition == .uncertain })
            #expect(body["final_disposition"] as? String == "stopped_with_residuals")
        } else {
            let current = try #require(surface.batch)
            #expect(current.exclusive(current.pairs[surface.redrawAtRefusal ? 27 : 0].track))
            #expect(surface.inverseWrites == Array((0..<count).reversed()))
            #expect(surface.names == capture.tracks.map(\.name))
            #expect(body["final_disposition"] as? String == "stopped_fully_compensated")
        }
    }

    @Test(arguments: [false, true])
    func inverseWaitsOnlyForOriginalSelection(_ returns: Bool) async throws {
        let (f, _, batch) = try await colorBatchFixture()
        let origin = batch.pairs[0].track
        f.builder.setAttribute(f.rail, kAXSelectedChildrenAttribute as String, [f.headers[0]])
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        var reads = 0
        let settled = await ApprovedSessionRepair.originalSelectionSettles {
            reads += 1
            if returns && reads == 2 {
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
            }
            return batch.exclusive(origin)
        }
        if returns { #expect(settled) } else { #expect(!settled) }
        #expect(reads == (returns ? 2 : 13))
        #expect(f.mixerSelectionWrites.isEmpty)
    }

    @Test func orderedNameAfterColorsRequiresSamePlaceAndNeighbours() async throws {
        let (f, capture, batch) = try await colorBatchFixture()
        let replacements = f.strips.indices.map { i in
            let strip = f.builder.element(1_688_990 + i)
            f.builder.setRole(strip, kAXLayoutItemRole as String)
            let field = f.builder.element(1_688_980 + i)
            f.builder.setRole(field, kAXTextFieldRole as String)
            f.builder.setAttribute(field, kAXDescriptionAttribute as String, "Name")
            f.builder.setAttribute(field, kAXValueAttribute as String, capture.tracks[i].name)
            f.builder.setChildren(strip, [field])
            return strip
        }
        f.builder.setChildren(f.mixer, replacements)
        f.builder.setAttribute(f.rail, kAXSelectedChildrenAttribute as String, [f.headers[0]])
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [replacements[0]])
        let current = try #require(batch.renewed(capture))
        #expect(current.exclusive(current.pairs[0].track))
        #expect(current.holds(current.pairs[0]))
        #expect(current.holds(current.pairs[1]))
        #expect(!batch.holds(batch.pairs[0]))
        f.builder.setAttribute(f.builder.element(1_688_981), kAXValueAttribute as String, "Changed")
        #expect(batch.renewed(capture) == nil)
        f.builder.setAttribute(f.builder.element(1_688_981), kAXValueAttribute as String, "Duplicate")
        f.builder.setChildren(f.mixer, Array(replacements.reversed()))
        #expect(batch.renewed(capture) == nil)
        f.builder.setChildren(f.mixer, replacements)
        f.builder.setChildren(f.rail, Array(f.headers.reversed()))
        #expect(batch.renewed(capture) == nil)
    }

    @Test func orderedNameStepRequiresTheOriginalHeaderAndStrip() async throws {
        let (f, _, batch) = try await colorBatchFixture()
        let pairs = batch.pairs
        #expect(batch.holds(pairs[0]))
        #expect(batch.headerMatches(pairs[1], allowed: ["Duplicate"]))
        // A user edits the next row while the first step owns its receipt.
        f.builder.setAttribute(f.headers[1], kAXTitleAttribute as String, "User edit")
        #expect(!batch.headerMatches(pairs[1], allowed: ["Duplicate", "Planned"]))
        #expect(batch.headerMatches(pairs[1], allowed: ["User edit"]))
        f.builder.setAttribute(f.app, kAXWindowsAttribute as String, [AXUIElement]())
        #expect(!batch.headerMatches(pairs[1], allowed: ["User edit"]))
        f.builder.setAttribute(f.app, kAXWindowsAttribute as String, [f.window])
        #expect(batch.heldHeaders(for: pairs[0].track)?.count == pairs.count)
        f.builder.setChildren(f.mixer, Array(f.strips.reversed()))
        #expect(!batch.holds(pairs[0]))
        f.builder.setChildren(f.mixer, [f.builder.element(1_688_999), f.strips[1]])
        #expect(!batch.holds(pairs[0]))
        f.builder.setChildren(f.mixer, f.strips)
        f.builder.setChildren(f.rail, Array(f.headers.reversed()))
        #expect(batch.heldHeaders(for: pairs[0].track) == nil)
        #expect(!batch.holds(pairs[0]))
    }

    @Test func orderedPairsNeedNoSelectionInverseOnlyWhenUntouched() async throws {
        let f = try await Self.labelledInspection()
        let retained = await f.cache.retainedInspection(id: f.snapshot)
        var fresh = try #require(retained?.capture.freshPopulation)
        fresh.uiEffects = .init()
        #expect(!fresh.namingSelectionPreserved)
        for i in fresh.selectionAssociations.indices {
            fresh.selectionAssociations[i].source = "held_unique_order_selected_child"
        }
        #expect(fresh.namingSelectionPreserved)
        fresh.uiEffects.attempted = ["mixer_selection"]
        #expect(!fresh.namingSelectionPreserved)
        fresh.uiEffects = .init(restoration: "not_restored")
        #expect(!fresh.namingSelectionPreserved)
    }

    @Test func fullPreviewOffersOneRetainedApplyForItsLiveNames() async throws {
        let f = try await Self.labelledInspection()
        let plan = try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await Self.organize(f.snapshot, overrides: [
                .object(["target_ref": .string(f.refs[0]), "name": .string("Lead")])
            ], cache: f.cache, registry: f.registry)
        }
        let live = try #require(plan["live_plan"] as? [String: Any])
        let call = try #require(plan["apply"] as? [String: Any])
        #expect(call["command"] as? String == "apply_session_repair")
        let deferred = try #require(plan["copy_only"] as? [[String: Any]])
        #expect(deferred.contains { $0["kind"] as? String == "color" })
        #expect(plan["apply_scope"] as? String == "live_plan_only")
        let confirmed = try #require(call["confirmed"] as? Bool)
        #expect(!confirmed)
        let id = try #require(call["plan_id"] as? String)
        let digest = try #require(call["digest"] as? String)
        #expect(live["plan_id"] as? String == id)
        #expect(live["digest"] as? String == digest)
        let retained = await f.cache.retainedRepairPlan(id: id, digest: digest)
        #expect(retained != nil)
        let steps = try #require(live["steps"] as? [[String: Any]])
        #expect(steps.count == 1)
        #expect(steps.first?["associated_strip_names"] is [[String: Any]])
    }

    @Test func organizeNameIntentRetained() async throws {
        let f = try await Self.labelledInspection()
        let args: [String: Value] = ["snapshot_id": .string(f.snapshot), "steps": .array([.string("name")]),
            "overrides": .array([.object(["target_ref": .string(f.refs[0]), "name": .string("Lead")])])]
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await ProjectDispatcher.handle(command: "organize_plan", params: args, router: ChannelRouter(),
                                           cache: f.cache, targetRegistry: f.registry)
        }
        let plan = try #require(sharedJSONObject(sharedToolText(result)))
        let id = try #require(plan["plan_id"] as? String)
        let digest = try #require(plan["digest"] as? String)
        let retained = await f.cache.retainedRepairPlan(id: id, digest: digest)
        let original = try #require(retained.flatMap(sharedJSONObject))
        #expect(original["digest"] as? String == digest)
        #expect(plan["summary"] != nil && original["summary"] == nil)
    }

    @Test func stackPreviewRequiresFlatCoverage() throws {
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "Kick"), input(1, "Snare"), input(2, "Take")], overrides: [])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        let stack = try #require(steps.first { $0["kind"] as? String == "stack" })
        #expect(stack["members"] as? [String] == ["trk_0", "trk_1"])
        let stackExecutable = try #require(stack["executable"] as? Bool)
        #expect(!stackExecutable)
    }

    @Test func unknownNameRequiresExplicitRename() throws {
        let inputs = [input(0, "Take_14.wav"), input(1, "Take_15.wav")]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs,
            overrides: [.init(targetRef: "trk_1", group: nil, name: "Room")])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["target_ref"] as? String } == ["trk_1"])
        #expect(plan["unclassified_count"] as? Int == 2)
    }

    @Test func colourOverrideDoesNotAuthorizeCleanupOrWrite() throws {
        let options = try #require(SessionOrganizePlanner.parseOverrides(.array([
            .object(["target_ref": .string("trk_0"), "color": .string("pink")])
        ])))
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
                                               inputs: [input(0, "Take_14.wav")], overrides: options)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.count == 1)
        #expect(steps.first?["color"] as? String == "pink")
        let firstStepExecutable = try #require(steps.first?["executable"] as? Bool)
        #expect(!firstStepExecutable)
        #expect(SessionOrganizePlanner.parseOverrides(.array([
            .object(["target_ref": .string("trk_0"), "color": .string("bogus")])
        ])) == nil)
    }

    @Test("overrides are parsed strictly")
    func overrides() {
        #expect(SessionOrganizePlanner.parseOverrides(nil) == [])
        #expect(SessionOrganizePlanner.parseOverrides(.array([.object(["target_ref": .string("trk_1"), "group": .string("bass")])]))?.first?.group == .bass)
        #expect(SessionOrganizePlanner.parseOverrides(.array([.object(["target_ref": .string("trk_1")])])) == nil)
        #expect(SessionOrganizePlanner.parseOverrides(.array([.object(["target_ref": .string("trk_1"), "group": .string("horns")])])) == nil)
        #expect(SessionOrganizePlanner.parseOverrides(.array([.object(["target_ref": .string("3"), "name": .string("x")])])) == nil)
        let duplicate = Value.object(["target_ref": .string("trk_1"), "name": .string("x")])
        #expect(SessionOrganizePlanner.parseOverrides(.array([duplicate, duplicate])) == nil)
    }

    @Test("dispatcher refuses an unknown snapshot without writing")
    func staleSnapshot() async throws {
        let result = await ProjectDispatcher.handle(
            command: "organize_plan", params: ["snapshot_id": .string("missing")],
            router: ChannelRouter(), cache: StateCache())
        let isError = try #require(result.isError)
        #expect(isError)
        let text = result.content.compactMap { if case .text(let t, _, _) = $0 { return t } else { return nil } }.joined()
        #expect(text.contains("stale_snapshot"))
        #expect(text.contains("\"write_attempted\":false"))
    }
}

private extension SessionOrganizePlanner.Input {
    func withoutRef() -> Self {
        .init(trackIndex: trackIndex, name: name, type: type, isStackHeader: isStackHeader, targetRef: nil)
    }
}
