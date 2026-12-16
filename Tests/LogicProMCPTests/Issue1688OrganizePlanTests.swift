@preconcurrency import ApplicationServices
import Foundation
import Testing
import MCP
@testable import LogicProMCP

@Suite("Issue1688 organize dry-run plan")
struct Issue1688OrganizePlanTests {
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
        #expect(SessionOrganizePlanner.classify(name: "Bassoon", type: .audio).group == .orchestral)
        #expect(SessionOrganizePlanner.classify(name: "Sub Bass", type: .audio).group == .bass)
        #expect(SessionOrganizePlanner.classify(name: "보컬 메인", type: .audio).group == .vocals)
        #expect(SessionOrganizePlanner.classify(name: "ドラム", type: .audio).group == .drums)
        #expect(SessionOrganizePlanner.classify(name: "钢琴", type: .audio).group == .keys)
        #expect(SessionOrganizePlanner.classify(name: "Gitarre", type: .audio).group == .guitars)
    }

    @Test("A role or song section alone does not identify an instrument")
    func roleAndSectionNames() {
        for name in ["Lead", "Lead2", "Chorus", "Chorus_03.wav"] {
            let decision = SessionOrganizePlanner.classify(name: name, type: .audio)
            #expect(decision.group == .other)
            #expect(decision.signal == .none)
        }
        for name in ["Lead Guitar", "Chorus_Gitarre", "Lead 기타", "Lead ギター", "Chorus 吉他"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .guitars)
        }
        #expect(SessionOrganizePlanner.classify(name: "Lead 보컬", type: .audio).group == .vocals)
        #expect(SessionOrganizePlanner.classify(name: "Lead Synth", type: .audio).group == .synths)
        #expect(SessionOrganizePlanner.classify(name: "Chorus", type: .drummer).group == .drums)
    }

    @Test("Chinese low register names do not imply a bass part")
    func chineseRegisterNames() throws {
        for name in ["低音提琴_02.wav", "中提琴", "大提琴"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .orchestral)
        }
        for name in ["低音", "低音管", "低音管 贝斯", "低音提琴 貝斯", "低音吉他"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).signal == .none)
        }
        for name in ["貝斯", "贝斯"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .bass)
        }
        #expect(SessionOrganizePlanner.classify(name: "低音鼓", type: .audio).group == .drums)
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "低音"), input(1, "低音提琴"), input(2, "大提琴")],
            overrides: [], stackKind: .folder)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["target_ref"] as? String } == ["trk_1", "trk_2"])
        #expect(steps.compactMap { $0["member_refs"] as? [String] } == [["trk_1", "trk_2"]])
    }

    @Test func leadingTrackNumbersKeepConflictingPartsOutOfStacks() throws {
        let names = ["01Vox_Piano.wav", "02Kick2_Piano.aif", "03Gitarre鋼琴", "04Batería_Piano"]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: names.enumerated().map { input($0.offset, $0.element) }, overrides: [],
            includeRenames: false, stackKind: .folder)
        #expect(plan["unclassified_count"] as? Int == names.count)
        #expect(try #require(plan["steps"] as? [[String: Any]]).isEmpty)
        #expect(SessionOrganizePlanner.classify(name: "01Double_Bass.wav", type: .audio).group == .orchestral)
        #expect(SessionOrganizePlanner.classify(name: "02Vox2.wav", type: .audio).group == .vocals)
        #expect(SessionOrganizePlanner.classify(name: "01Bassoonist", type: .audio).signal == .none)
        #expect(SessionOrganizePlanner.classify(name: "808", type: .audio).group == .bass)
    }

    @Test func adjacentScriptsPreserveCompetingInstrumentNames() throws {
        let names = ["Piano보컬", "보컬Guitar2", "Voxドラム", "ギターVox", "钢琴Bass", "Bass鋼琴"]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: names.enumerated().map { input($0.offset, $0.element) }, overrides: [], stackKind: .folder)
        #expect(plan["unclassified_count"] as? Int == names.count)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.isEmpty)
        for name in ["Vox보컬", "人聲Vox2", "人声Vocals"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .vocals)
        }
        #expect(SessionOrganizePlanner.classify(name: "Bassoon钢琴", type: .audio).signal == .none)
        #expect(SessionOrganizePlanner.classify(name: "Grosse楽器Caisse", type: .audio).signal == .none)
        #expect(SessionOrganizePlanner.classify(name: "Bateri\u{301}a鋼琴", type: .audio).signal == .none)
        #expect(SessionOrganizePlanner.classify(name: "Contrabassist鋼琴", type: .audio).group == .keys)
    }

    @Test(arguments: [30, 60])
    func doubleBassNamesUseTheSameGroupInEveryLanguage(count: Int) throws {
        // Logic's Contrabass and the loop browser's Double Bass rows.
        let names = ["Contrabass", "Double Bass", "Kontrabass", "Contrabajo", "Contrebasse",
                     "Contrabasso", "Basso_doppio02.wav", "Contrabaixo", "콘트라베이스", "더블 베이스",
                     "コントラバス", "ダブルベース", "低音提琴", "低音大提琴"]
        let tracks = (0..<count).map { index in
            input(index, index < names.count ? names[index] : "Audio \(index + 1)")
        }
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: tracks,
            overrides: [], includeRenames: false, stackKind: .folder)
        #expect(plan["unclassified_count"] as? Int == count - names.count)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["color"] as? String } == Array(repeating: "brown", count: names.count))
        #expect(steps.compactMap { $0["member_refs"] as? [String] } == [names.indices.map { "trk_\($0)" }])
        #expect(!steps.contains { $0["kind"] as? String == "move" })
        for name in ["더블_베이스_베이스", "콘트라베이스Bass", "ダブルベース / ベース", "Basso doppio Basso"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).signal == .none)
        }
        for name in ["베이스", "ベース", "Basso", "Basso / Doppio"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .bass)
        }
    }

    @Test func bassClarinetNamesKeepTheInstrumentAndConflictingPartsSeparate() throws {
        let parts = ["Bass Clarinet", "Bassklarinette", "Clarinette_Basse02.wav",
                     "Clarinete Bajo", "Clarinetto Basso", "Clarinete Baixo"]
        let names = ["Bass"] + parts + ["Cello"]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: names.enumerated().map { input($0.offset, $0.element) }, overrides: [], stackKind: .folder)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["color"] as? String } ==
                ["purple"] + Array(repeating: "brown", count: parts.count + 1))
        #expect(steps.compactMap { $0["member_refs"] as? [String] } ==
                [(1..<names.count).map { "trk_\($0)" }])
        for name in ["Clarinette Basse Basse", "Bajo Clarinete Bajo", "Clarinete / Baixo",
                     "Clarinetto Basso Piano", "Bassklarinette Vox"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).signal == .none)
        }
        for name in ["Klarinette", "Clarinette", "Clarinete", "Clarinetto"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .orchestral)
        }
    }

    @Test(arguments: [30, 60])
    func compoundSeparatorsKeepThePreviewBoundToTheRightTracks(count: Int) throws {
        let names = ["Bass-Drum02.wav", "Caisse-Claire", "Caisse / Claire", "Grosse+Caisse",
                     "Bass-Guitar", "Bass / Guitar", "Double-Bass", "Clarinette-Basse", "Cello"]
        let tracks = (0..<count).map { input($0, $0 < names.count ? names[$0] : "Audio \($0 + 1)") }
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: tracks,
            overrides: [], stackKind: .folder)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(plan["unclassified_count"] as? Int == count - 6)
        let colors = steps.filter { $0["kind"] as? String == "color" }
        #expect(colors.compactMap { $0["target_ref"] as? String } ==
                ["trk_0", "trk_1", "trk_4", "trk_6", "trk_7", "trk_8"])
        #expect(colors.compactMap { $0["color"] as? String } ==
                ["yellow", "yellow", "purple", "brown", "brown", "brown"])
        #expect(steps.compactMap { $0["member_refs"] as? [String] } ==
                [["trk_0", "trk_1"], ["trk_6", "trk_7", "trk_8"]])
        #expect(!steps.contains { $0["kind"] as? String == "move" })
    }

    @Test func compoundInstrumentNamesKeepIndependentEvidence() throws {
        for (name, group) in [("Double_Bass02.wav", SessionOrganizePlanner.Group.orchestral),
                              ("BASS DRUM2", .drums), ("Bass Guitar", .bass),
                              ("Bass Clarinet", .orchestral)] {
            let result = SessionOrganizePlanner.classify(name: name, type: .audio)
            #expect(result.group == group)
            #expect(result.signal == .nameKeyword)
        }
        for name in ["Double Bass Bass", "Bass Drum Piano", "Bass / Guitar", "Bass Guitar ドラム",
                     "Bass Drum Bass Guitar", "Double Bass Drum"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).signal == .none)
        }
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "Bass Drum"), input(1, "Kick"), input(2, "Double Bass"), input(3, "Cello")],
            overrides: [], stackKind: .folder)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["color"] as? String } == ["yellow", "yellow", "brown", "brown"])
        #expect(steps.compactMap { $0["member_refs"] as? [String] } ==
                [["trk_0", "trk_1"], ["trk_2", "trk_3"]])
        #expect(!steps.contains { $0["kind"] as? String == "move" })
    }

    @Test("French drum names require adjacent words and preserve competing instrument evidence")
    func frenchDrumPhrases() throws {
        for name in ["Grosse", "Grosse2", "Grosse prise caisse", "Caisse", "Claire", "Caisse claire Piano"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).signal == .none)
        }
        for name in ["Grosse_Caisse.wav", "Caisse-Claire2", "Mic CAISSE CLAIRE 01.aif"] {
            #expect(SessionOrganizePlanner.classify(name: name, type: .audio).group == .drums)
        }
        #expect(SessionOrganizePlanner.classify(name: "Grosse Basse", type: .audio).group == .bass)
        #expect(SessionOrganizePlanner.classify(name: "Grosse Voix", type: .audio).group == .vocals)
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "Grosse"), input(1, "Grosse Caisse"), input(2, "Caisse Claire")],
            overrides: [], stackKind: .folder)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["target_ref"] as? String } == ["trk_1", "trk_2"])
        #expect(steps.compactMap { $0["member_refs"] as? [String] } == [["trk_1", "trk_2"]])
    }

    @Test("Contradictory instrument names cannot assign colors or form a stack")
    func conflictingNameGroups() throws {
        for name in ["Piano Vox", "Vox Piano", "Guitar 피아노", "钢琴 吉他", "ギター ドラム", "Gitarre Violon"] {
            let decision = SessionOrganizePlanner.classify(name: name, type: .audio)
            #expect(decision.group == .other)
            #expect(decision.signal == .none)
        }
        #expect(SessionOrganizePlanner.classify(name: "Vox 보컬", type: .audio).group == .vocals)
        #expect(SessionOrganizePlanner.classify(name: "Kick Snare", type: .audio).group == .drums)
        #expect(SessionOrganizePlanner.classify(name: "Guitar 피아노", type: .drummer).signal == .trackType)
        let tracks = [input(0, "Piano Vox"), input(1, "Vox Piano")]
        let preview = SessionOrganizePlanner.plan(snapshotID: "snap", projectRef: "prj", inputs: tracks,
                                                  overrides: [], stackKind: .folder)
        #expect(preview["unclassified_count"] as? Int == 2)
        let steps = try #require(preview["steps"] as? [[String: Any]])
        #expect(steps.isEmpty)
        let override = SessionOrganizePlanner.Override(targetRef: "trk_1", group: .keys, name: nil)
        let resolved = SessionOrganizePlanner.plan(snapshotID: "snap", projectRef: "prj", inputs: tracks,
                                                   overrides: [override])
        #expect(resolved["unclassified_count"] as? Int == 1)
        let colors = try #require(resolved["steps"] as? [[String: Any]])
        #expect(colors.compactMap { $0["target_ref"] as? String } == ["trk_1"])
    }

    @Test("name cleanup strips audio extensions and underscores only")
    func cleanup() {
        #expect(SessionOrganizePlanner.cleanName("Lead_Vox_01.wav") == "Lead Vox 01")
        #expect(SessionOrganizePlanner.cleanName("Kick  In.AIFF") == "Kick In")
        #expect(SessionOrganizePlanner.cleanName("v1.2") == "v1.2")
        #expect(SessionOrganizePlanner.cleanName(".wav") == ".wav")
        #expect(SessionOrganizePlanner.cleanName("Lead_Vox.WAV ") == "Lead Vox")
    }

    @Test func cleanupDoesNotProposeAnotherRenameAfterReinspection() throws {
        for original in ["Lead_Vox.wav.AIF", "Lead_Vox.FLAC___", "Lead_Vox.aiff_ .m4a", "Lead_Vox.caf.mp3"] {
            let first = SessionOrganizePlanner.plan(snapshotID: "first", projectRef: "prj",
                inputs: [input(0, original)], overrides: [], includeColors: false)
            let steps = try #require(first["steps"] as? [[String: Any]])
            let name = try #require(steps.first?["to"] as? String)
            #expect(name == "Lead Vox")
            let second = SessionOrganizePlanner.plan(snapshotID: "second", projectRef: "prj",
                inputs: [input(0, name)], overrides: [], includeColors: false)
            let remaining = try #require(second["steps"] as? [[String: Any]])
            #expect(remaining.isEmpty)
        }
        #expect(SessionOrganizePlanner.cleanName(".wav.mp3") == ".wav")
        #expect(SessionOrganizePlanner.cleanName("Mix.v2.wav") == "Mix.v2")
        #expect(SessionOrganizePlanner.cleanName("Mix.wav.notes") == "Mix.wav.notes")
    }

    @Test("plan lists rename, color and move with target_ref; preserved tracks get no steps")
    func plan() throws {
        let inputs = [
            input(0, "Audio 1"),
            input(1, "Lead_Vox.wav"),
            input(2, "Kick"),
            input(3, "Aux 1", .aux),
            input(4, "Stereo Out", .master),
            input(5, "Pad", .softwareInstrument),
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
            #expect(step["from_position"] as? Int == order.firstIndex(of: ref))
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

    @Test("A fixed track never becomes a move target, including an explicit other override")
    func moveAroundFixedTracks() throws {
        let names = ["Audio 1", "Guitar", "Bass", "Audio 4", "Piano", "Kick", "Vox", "Audio 8"]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: names.enumerated().map { input($0.offset, $0.element) },
            overrides: [.init(targetRef: "trk_4", group: .other, name: nil)])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        let moves = steps.filter { $0["kind"] as? String == "move" }
        let refs = moves.compactMap { $0["target_ref"] as? String }
        #expect(Set(refs).isDisjoint(with: ["trk_0", "trk_3", "trk_4", "trk_7"]))
        #expect(Set(refs).count == moves.count)
        let expected = [0, 6, 5, 3, 4, 2, 1, 7].map { "trk_\($0)" }
        #expect(plan["planned_order"] as? [String] == expected)
        #expect(replay(names.indices.map { "trk_\($0)" }, steps) == expected)
    }

    @Test("a stack header or unread stack state withholds every move")
    func stacksWithholdMoves() {
        for stack in [true, nil] as [Bool?] {
            let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
                inputs: [input(0, "Bass"), input(1, "Vox"), input(2, "Group", stack: stack)], overrides: [])
            let steps = plan["steps"] as? [[String: Any]] ?? []
            #expect(!steps.contains { $0["kind"] as? String == "move" })
            #expect(plan["moves_withheld"] is String)
            let actual = replay(["trk_0", "trk_1"], steps)
            #expect(plan["planned_order"] as? [String] == actual)
        }
    }

    @Test("An ordinary header below a possible stack is not proof of root membership")
    func preservePossibleStackMembers() throws {
        for header in [true, nil] as [Bool?] {
            let inputs = [input(2, "Kick_In.wav"), input(1, "Group", stack: header), input(0, "Vox_Main")]
            let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs,
                overrides: [.init(targetRef: "trk_2", group: .keys, name: "Keys", color: "green")])
            let steps = try #require(plan["steps"] as? [[String: Any]])
            #expect(steps.compactMap { $0["target_ref"] as? String } == ["trk_0", "trk_0"])
            #expect(plan["unmatched_overrides"] as? [String] == ["trk_2"])
            #expect(SessionOrganizePlanner.renameIntent(plan, projectRef: "prj_1") == nil)
            let automatic = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs,
                                                        overrides: [])
            #expect(automatic["planned_order"] as? [String] == ["trk_0"])
        }
    }

    @Test func observedHierarchyProtectsChildrenAndReleasesRoots() throws {
        var child = input(0, "Kick_In.wav")
        child.observedDepth = 2
        var root = input(3, "Vox_Main")
        root.observedDepth = 0
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [child, input(1, "Group", stack: true), input(2, "Pad_Main"), root], overrides: [])
        let rows = try #require(plan["tracks"] as? [[String: Any]])
        #expect(rows.compactMap { $0["excluded"] as? String } ==
                ["stack_member_preserved", "stack_header_preserved", "stack_membership_unverified"])
        #expect(plan["planned_order"] as? [String] == ["trk_3"])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["target_ref"] as? String } == ["trk_3", "trk_3"])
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

    @Test func importedDefaultNumbersStayUnclassifiedAcrossCleanup() throws {
        for names in [["Audio_808.wav", "Inst  808.AIF"], ["Audio 808", "Inst 808"]] {
            let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
                inputs: names.enumerated().map { input($0.offset, $0.element) }, overrides: [],
                stackKind: .folder)
            let steps = try #require(plan["steps"] as? [[String: Any]])
            #expect(plan["unclassified_count"] as? Int == 2)
            #expect(steps.allSatisfy { $0["kind"] as? String == "rename" })
        }
        #expect(SessionOrganizePlanner.classify(name: "808.wav", type: .audio).group == .bass)
    }

    @Test func defaultTrackOrdinalsStayNeutralWithSuffixes() throws {
        let names = ["Audio_808_02.wav", "Inst 808 (3)", "Audio 808 - Vox", "Inst_808_보컬"]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: names.enumerated().map { input($0.offset, $0.element) },
            overrides: [], stackKind: .folder)
        let rows = try #require(plan["tracks"] as? [[String: Any]])
        #expect(rows.compactMap { $0["group"] as? String } == ["other", "other", "vocals", "vocals"])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["color"] as? String } == ["red", "red"])
        #expect(steps.compactMap { $0["member_refs"] as? [String] } == [["trk_2", "trk_3"]])
        #expect(SessionOrganizePlanner.classify(name: "Audio 808 808", type: .audio).group == .bass)
        #expect(SessionOrganizePlanner.classify(name: "Take 808 Vox", type: .audio).signal == .none)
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

    private static func labelledInspection(navigation: Bool = true, count: Int = 2) async throws
        -> (f: Issue965HeldSelectionAssociationTests.Fixture, cache: StateCache, registry: TargetRegistry,
            snapshot: String, refs: [String]) {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(trackCount: count)
        let cache = StateCache(), registry = TargetRegistry()
        for index in f.strips.indices {
            addStripText(f, strip: index, id: 1_965_980 + index, description: "label",
                         value: index == 1 ? "Drummer 2" : "Audio \(index + 1)")
        }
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

    @Test(arguments: [(17, 17), (18, 18), (30, 17), (30, 30), (60, 17), (60, 60), (61, 61)])
    func renameOnlyRetainsEveryApprovedTargetOrRefuses(trackCount: Int, count: Int) async throws {
        let s = try await Self.labelledInspection(count: trackCount)
        try #require(s.refs.count == trackCount)
        // The deadline applies to changed names, even on a larger rail.
        // Spread partial changes across the rail and supply them backwards.
        // Execution and recovery must still follow the physical preview order.
        let targets = (0..<count).map { s.refs[$0 * (trackCount - 1) / max(1, count - 1)] }
        let overrides: [Value] = targets.enumerated().reversed().map { index, ref in
            .object(["target_ref": .string(ref), "name": .string("Kick \(index)")])
        }
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await FeatureFlags.withAdr004MutationSagaForTests(true) {
                await ProjectDispatcher.handle(command: "organize_plan", params: [
                    "snapshot_id": .string(s.snapshot), "rename_only": .bool(true), "overrides": .array(overrides)
                ], router: ChannelRouter(), cache: s.cache, targetRegistry: s.registry)
            }
        }
        let json = sharedToolText(result)
        let preview = try #require(sharedJSONObject(json))
        if count > 60 {
            #expect(preview["state"] as? String == "C")
            #expect(preview["plan_id"] == nil)
            return
        }
        let id = try #require(preview["plan_id"] as? String)
        let digest = try #require(preview["digest"] as? String)
        #expect(await s.cache.retainedRepairPlan(id: id, digest: digest) == json)
        let steps = try #require(preview["steps"] as? [[String: Any]])
        #expect(steps.count == count)
        for (index, ref) in targets.enumerated() {
            let step = try #require(steps.first { $0["target_ref"] as? String == ref })
            #expect((step["after"] as? [String: Any])?["name"] as? String == "Kick \(index)")
        }
        let executable = try #require(preview["executable"] as? Bool)
        let approval = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await FeatureFlags.withAdr004MutationSagaForTests(true) {
                await ApprovedSessionRepair.retained(id: id, digest: digest, key: "organize-large",
                    cache: s.cache, registry: s.registry, journal: SagaJournal())
            }
        }
        if count >= 18 {
            #expect(!executable)
            #expect(preview["reasons"] as? [String] == ["deadline_budget_exceeded"])
            #expect(approval == nil)
            return
        }
        #expect(executable)
        let retained = try #require(approval)
        let saga = MutationSaga(targetRegistry: s.registry, enabled: true, approvedSessionRepair: retained,
                                routeAvailable: { _ in true })
        let preflight = await saga.preflight(retained.plan)
        #expect(preflight.issues.isEmpty)
        let refusal = retained.nameGoalRefusal()
        let refused = try #require(sharedJSONObject(refusal.body))
        #expect(refused["final_disposition"] as? String == "refused_before_write")
        let replay = try #require(sharedJSONObject(SagaWire.duplicateOutcome(refusal).body))
        let gate = LogicMutationGate()
        let owner = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(owner) }
        let resultAtGate = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await FeatureFlags.withAdr004MutationSagaForTests(true) {
                await SystemDispatcher.handle(command: "saga_execute", params: [:], router: ChannelRouter(),
                    cache: s.cache, targetRegistry: s.registry, dialogPresent: { false },
                    sagaJournal: SagaJournal(), mutationGate: gate, approvedSessionRepair: retained)
            }
        }
        let busy = try #require(sharedJSONObject(sharedToolText(resultAtGate)))
        #expect(busy["error"] as? String == "mutating_operation_in_progress")
        #expect(gate.stillOwns(owner))
        for receipt in [busy, refused, replay] {
            #expect(receipt["plan_id"] as? String == id)
            #expect(receipt["digest"] as? String == digest)
            let rows = try #require(receipt["rename_progress"] as? [[String: Any]])
            #expect(rows.compactMap { $0["step_index"] as? Int } == Array(0..<count))
            #expect(rows.compactMap { $0["target_ref"] as? String } == steps.compactMap { $0["target_ref"] as? String })
            #expect(rows.compactMap { $0["status"] as? String } == Array(repeating: "not_run", count: count))
        }
        let compiled = retained.plan.steps
        #expect(compiled.allSatisfy { $0.operationID == .tracksRename })
        #expect(compiled.compactMap { $0.targetRef?.rawValue } == steps.compactMap { $0["target_ref"] as? String })
        #expect(compiled.compactMap { $0.params["name"]?.stringValue } == steps.compactMap {
            ($0["after"] as? [String: Any])?["name"] as? String
        })

        let interrupt = trackCount > count
        let executor = RenameExecutor("complete")
        let outcome = await saga.execute(retained.plan, executor: executor, cancellationRequested: {
            guard interrupt else { return false }
            return await executor.calls == 8
        })
        let stored = SagaWire.storedOutcome(plan: retained.plan, outcome: outcome)
        let expectedStatuses = interrupt
            ? Array(repeating: "recovered", count: 8) + Array(repeating: "not_run", count: count - 8)
            : Array(repeating: "done", count: count)
        for receipt in [stored.body, SagaWire.duplicateOutcome(stored).body] {
            let body = try #require(sharedJSONObject(receipt))
            let rows = try #require(body["rename_progress"] as? [[String: Any]])
            #expect(rows.compactMap { $0["target_ref"] as? String } == targets)
            #expect(rows.compactMap { $0["status"] as? String } == expectedStatuses)
        }
        let names = await executor.names
        if interrupt {
            #expect(Set(names.keys.map(\.rawValue)) == Set(targets.prefix(8)))
            #expect(names.values.allSatisfy { $0.stringValue == "Duplicate" })
            #expect(await executor.calls == 16)
        } else {
            #expect(await executor.calls == count)
            for (index, step) in compiled.enumerated() {
                let ref = try #require(step.targetRef)
                #expect(names[ref]?.stringValue == "Kick \(index)")
            }
        }
    }

    private actor RenameExecutor: SagaStepExecutor {
        let scenario: String
        var names: [TargetReference: Value] = [:]
        var calls = 0

        init(_ scenario: String) { self.scenario = scenario }

        func readState(_ step: SagaStep) async -> ObservedState? {
            guard let ref = step.targetRef else { return nil }
            if scenario == "unreadable", calls == 1, names[ref] == nil { return nil }
            return ObservedState(value: names[ref] ?? .string("Duplicate"), evidence: "fixture")
        }

        func run(_ step: SagaStep) async -> StepResult {
            calls += 1
            if calls == 2, scenario == "refuse" || scenario == "external" || scenario == "unicodeEdit" {
                if scenario == "unicodeEdit", let first = names.keys.first { names[first] = .string("Cafe\u{301}") }
                if scenario == "external", let first = names.keys.first { names[first] = .string("External") }
                return StepResult(state: .stateC, writeBoundaryCrossed: false, detail: "refused")
            }
            if let ref = step.targetRef { names[ref] = step.params["name"] }
            if scenario == "unicodeRead", calls == 1, let ref = step.targetRef {
                names[ref] = .string("Cafe\u{301}")
            }
            return StepResult(state: .stateA, writeBoundaryCrossed: true, detail: "applied")
        }
    }

    @Test(arguments: ["complete", "refuse", "cancel", "external", "unreadable", "unicodeEdit", "unicodeRead"])
    func confirmedRenameProgressCoversTheEntirePreview(_ scenario: String) async throws {
        let s = try await Self.labelledInspection(count: 4)
        let overrides: [Value] = s.refs.enumerated().map { index, ref in
            .object(["target_ref": .string(ref), "name": .string(index == 0 ? "Caf\u{E9}" : "Kick \(index)")])
        }
        let approval = try await FeatureFlags.withAdr002TargetRefForTests(true) {
            try await FeatureFlags.withAdr004MutationSagaForTests(true) {
                let result = await ProjectDispatcher.handle(command: "organize_plan", params: [
                    "snapshot_id": .string(s.snapshot), "rename_only": .bool(true), "overrides": .array(overrides)
                ], router: ChannelRouter(), cache: s.cache, targetRegistry: s.registry)
                let preview = try #require(sharedJSONObject(sharedToolText(result)))
                let id = try #require(preview["plan_id"] as? String)
                let digest = try #require(preview["digest"] as? String)
                return try #require(await ApprovedSessionRepair.retained(id: id, digest: digest,
                    key: "rename-progress", cache: s.cache, registry: s.registry, journal: SagaJournal()))
            }
        }
        let plan = approval.plan
        let first = try #require(plan.steps.first)
        let changed = SagaStep(operationID: first.operationID, targetRef: first.targetRef,
            params: ["name": .string("Cafe\u{301}")], expectedInverse: first.expectedInverse)
        #expect(!approval.supports(changed))
        let saga = MutationSaga(targetRegistry: s.registry, enabled: true, approvedSessionRepair: approval,
                                routeAvailable: { _ in true })
        let executor = RenameExecutor(scenario)
        let outcome = await saga.execute(plan, executor: executor, cancellationRequested: {
            guard scenario == "cancel" else { return false }
            return await executor.calls == 1
        })
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome)
        let body = try #require(sharedJSONObject(stored.body))
        let rows = try #require(body["rename_progress"] as? [[String: Any]])
        #expect(rows.compactMap { $0["step_index"] as? Int } == [0, 1, 2, 3])
        #expect(rows.compactMap { $0["target_ref"] as? String } == plan.steps.compactMap { $0.targetRef?.rawValue })
        let expected = switch scenario {
        case "complete": ["done", "done", "done", "done"]
        case "cancel": ["recovered", "not_run", "not_run", "not_run"]
        case "unicodeRead": ["residual", "not_run", "not_run", "not_run"]
        case "external", "unicodeEdit": ["residual", "failed", "not_run", "not_run"]
        default: ["recovered", "failed", "not_run", "not_run"]
        }
        #expect(rows.compactMap { $0["status"] as? String } == expected)
        if scenario == "unicodeEdit" { #expect(await executor.calls == 2) }
        if scenario == "unicodeRead" { #expect(await executor.calls == 1) }
        let replay = try #require(sharedJSONObject(SagaWire.duplicateOutcome(stored).body))
        let repeated = try #require(replay["rename_progress"] as? [[String: Any]])
        #expect(repeated.compactMap { $0["status"] as? String } == expected)
        var raw = plan
        raw.canonicalPlanID = nil
        raw.canonicalDigest = nil
        let generic = try #require(sharedJSONObject(SagaWire.storedOutcome(plan: raw, outcome: outcome).body))
        #expect(generic["rename_progress"] == nil)
    }

    @Test("A missing Mixer pair leaves the visible order intact without suppressing independent renames")
    func incompleteAssociationsWithholdMoves() throws {
        let tracks = [input(0, "Bass_01"), input(1, "Audio 2", .unknown), input(2, "Kick"), input(3, "Vox")]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: tracks,
            overrides: [], includeColors: false, associationsComplete: false)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.compactMap { $0["kind"] as? String } == ["rename"])
        #expect(plan["moves_withheld"] as? String == "incomplete_track_associations")
        #expect(plan["planned_order"] as? [String] == ["trk_0", "trk_2", "trk_3"])
    }

    @Test(arguments: ["folder", "summing", "missing_pair", "missing_pair_move", "count_gap"])
    func stackPreviewFromWholeInspection(_ scenario: String) async throws {
        typealias Inspection = Issue965HeldSelectionAssociationTests
        let f = try Inspection.Fixture(withViewport: true, fourTracks: true)
        let cache = StateCache(), registry = TargetRegistry()
        let reader = try Inspection.configureSinglePage(f, fileCount: scenario == "count_gap" ? 5 : 4)
        let missingPair = scenario == "missing_pair" || scenario == "missing_pair_move"
        f.thirdRetainsPreviousFocus = missingPair
        for index in f.strips.indices {
            Self.addStripText(f, strip: index, id: 1_968_980 + index,
                              description: AXLocalePolicy.mixerStripTypeNumberLabel.canonical,
                              value: "\(AXLocalePolicy.mixerTypeFilterAudio.canonical) \(index + 1)")
        }
        let body = try await Inspection().inspect(f, cache: cache, fileReader: reader, registry: registry,
                                                  domains: ["tracks", "strips", "associations"])
        let snapshot = try #require(body["snapshot_id"] as? String)
        let tracks = try #require(body["tracks"] as? [String: Any])
        let rows = try #require(tracks["rows"] as? [[String: Any]])
        let refs = rows.compactMap { $0["track_ref"] as? String }
        try #require(refs.count == 4)
        let entries: [Value] = refs.enumerated().map { index, ref in
            let group = scenario == "missing_pair_move" && index == 0 ? "bass" : "drums"
            return .object(["target_ref": .string(ref), "group": .string(group)])
        }
        let kind = scenario == "summing" ? "summing" : "folder"
        let originalSelections = f.selections
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await ProjectDispatcher.handle(command: "organize_plan", params: [
                "snapshot_id": .string(snapshot), "overrides": .array(entries), "stack_kind": .string(kind)
            ], router: ChannelRouter(), cache: cache, targetRegistry: registry)
        }
        let plan = try #require(sharedJSONObject(sharedToolText(result)))
        let steps = try #require(plan["steps"] as? [[String: Any]])
        let stacks = steps.filter { $0["kind"] as? String == "stack" }
        if missingPair || scenario == "count_gap" {
            #expect(stacks.isEmpty)
            let reason = missingPair ? "incomplete_track_associations" : "incomplete_track_population"
            #expect(plan["stacks_withheld"] as? String == reason)
            #expect(plan["moves_withheld"] as? String == reason)
            #expect(!steps.contains { $0["kind"] as? String == "move" })
        } else {
            #expect(stacks.count == 1)
            #expect(stacks.first?["member_refs"] as? [String] == refs)
            #expect(stacks.first?["stack_kind"] as? String == kind)
        }
        #expect(f.selections == originalSelections)
    }

    @Test(arguments: ["folder", "summing"])
    func partialInspectionWithholdsStackPreview(_ kind: String) async throws {
        let s = try await Self.labelledInspection(count: 7)
        let groups = ["bass", "vocals", "other", "drums", "vocals", "bass", "other"]
        let entries: [Value] = zip(s.refs, groups).map { ref, group in
            .object(["target_ref": .string(ref), "group": .string(group)])
        }
        let params: [String: Value] = ["snapshot_id": .string(s.snapshot), "overrides": .array(entries),
            "include_colors": .bool(false), "include_renames": .bool(false), "stack_kind": .string(kind)]
        let admitted = await FeatureFlags.withAdr003StrictParamsForTests(true) {
            LogicProServer.strictParamValidationResult(tool: "logic_project", command: "organize_plan", params: params) == nil
        }
        #expect(admitted)
        let response = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await ProjectDispatcher.handle(command: "organize_plan", params: params,
                router: ChannelRouter(), cache: s.cache, targetRegistry: s.registry)
        }
        let plan = try #require(sharedJSONObject(sharedToolText(response)))
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(plan["stack_kind"] as? String == kind)
        #expect(plan["track_coverage"] as? String == "partial")
        #expect(plan["stacks_withheld"] as? String == "incomplete_track_population")
        #expect(!steps.contains { $0["kind"] as? String == "stack" })
        let attempted = try #require(plan["write_attempted"] as? Bool)
        #expect(!attempted)
    }

    @Test(arguments: [TrackStackKind.folder, .summing])
    func stackPreviewUsesOrderedReferencesOnly(_ kind: TrackStackKind) throws {
        let names = ["Bass", "Vox", "Audio 3", "Kick", "Voice", "Sub", "Audio 7"]
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: names.enumerated().map { input($0.offset, $0.element) }, overrides: [],
            includeRenames: false, includeColors: false, stackKind: kind)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        let stacks = steps.filter { $0["kind"] as? String == "stack" }
        #expect(stacks.compactMap { $0["group"] as? String } == ["vocals", "bass"])
        #expect(stacks.compactMap { $0["member_refs"] as? [String] } ==
            [["trk_1", "trk_4"], ["trk_0", "trk_5"]])
        for stack in stacks {
            #expect(stack["stack_kind"] as? String == kind.rawValue)
            let executable = try #require(stack["executable"] as? Bool)
            #expect(!executable)
        }
        #expect(plan["executable_step_count"] as? Int == 0)
    }

    @Test func stackPreviewRespectsProtectedSlotsAndIncompleteInspections() throws {
        let inputs = [input(0, "Kick"), input(1, "Snare"), input(2, "Master", .master),
                      input(3, "Drums"), input(4, "Audio 5"), input(5, "Drums")]
        func members(_ plan: [String: Any]) throws -> [[String]] {
            let steps = try #require(plan["steps"] as? [[String: Any]])
            return steps.compactMap { $0["member_refs"] as? [String] }
        }
        let disabled = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs, overrides: [])
        #expect(try members(disabled).isEmpty)
        let flat = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil, inputs: inputs,
            overrides: [], stackKind: .folder)
        #expect(try members(flat) == [["trk_0", "trk_1"]])
        for stack in [true, nil, false] as [Bool?] {
            let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
                inputs: inputs + [input(6, "Group", stack: stack)], overrides: [],
                stackKind: .summing, coverage: stack == false ? .partial : .complete)
            #expect(try members(plan).isEmpty)
            #expect(plan["stacks_withheld"] is String)
        }
    }

    @Test func previewSwitchesAreIndependentAndNeverDropOverrides() async throws {
        let s = try await Self.labelledInspection()
        let ref = try #require(s.refs.first)
        func request(_ options: [String: Value], _ fields: [String: Value]) async throws -> [String: Any] {
            var params = options
            params["snapshot_id"] = .string(s.snapshot)
            let entry = fields.merging(["target_ref": .string(ref)]) { _, new in new }
            params["overrides"] = .array([.object(entry)])
            let arguments = params
            let response = await FeatureFlags.withAdr002TargetRefForTests(true) {
                await ProjectDispatcher.handle(command: "organize_plan", params: arguments,
                    router: ChannelRouter(), cache: s.cache, targetRegistry: s.registry)
            }
            return try #require(sharedJSONObject(sharedToolText(response)))
        }
        let admitted = await FeatureFlags.withAdr003StrictParamsForTests(true) {
            LogicProServer.strictParamValidationResult(tool: "logic_project", command: "organize_plan",
                params: ["snapshot_id": .string(s.snapshot), "include_renames": .bool(true),
                         "include_colors": .bool(false)]) == nil
        }
        #expect(admitted)
        for names in [false, true] {
            for colors in [false, true] {
                var fields: [String: Value] = ["group": .string("bass")]
                if names { fields["name"] = .string("New Name") }
                let plan = try await request(["include_renames": .bool(names), "include_colors": .bool(colors)], fields)
                let steps = try #require(plan["steps"] as? [[String: Any]])
                let kinds = steps.compactMap { $0["kind"] as? String }
                #expect(kinds.filter { $0 == "rename" }.count == (names ? 1 : 0))
                if colors { #expect(kinds.contains("color")) } else { #expect(!kinds.contains("color")) }
                #expect(plan["executable_step_count"] as? Int == (names ? 1 : 0))
                let attempted = try #require(plan["write_attempted"] as? Bool)
                #expect(!attempted)
            }
        }
        for options: [String: Value] in [
            ["rename_only": .bool(true), "include_renames": .bool(false)],
            ["rename_only": .bool(true), "include_colors": .bool(true)],
            ["rename_only": .bool(true), "stack_kind": .string("folder")]
        ] {
            let refusal = try await request(options, ["name": .string("New Name")])
            #expect(refusal["plan_id"] == nil)
            let attempted = try #require(refusal["write_attempted"] as? Bool)
            #expect(!attempted)
        }
        let changes: [String: Value] = ["name": .string("New Name"), "color": .string("green")]
        for options: [String: Value] in [
            ["include_renames": .bool(false)], ["include_colors": .bool(false)],
            ["include_renames": .int(1)], ["include_colors": .string("true")],
            ["stack_kind": .bool(true)], ["stack_kind": .string("invalid")]
        ] {
            let refusal = try await request(options, changes)
            #expect(refusal["steps"] == nil)
            let attempted = try #require(refusal["write_attempted"] as? Bool)
            #expect(!attempted)
        }
    }

    @Test func colorOverridesAreBoundToThePreviewOnly() async throws {
        let s = try await Self.labelledInspection()
        let ref = try #require(s.refs.first)
        let entry: Value = .object(["target_ref": .string(ref), "name": .string("Kick"),
                                    "color": .string("purple")])
        let preview = try await Self.organize(s.snapshot, overrides: [entry], cache: s.cache, registry: s.registry)
        let steps = try #require(preview["steps"] as? [[String: Any]])
        let colors = steps.filter { $0["kind"] as? String == "color" && $0["target_ref"] as? String == ref }
        #expect(colors.count == 1)
        #expect(colors.first?["color"] as? String == "purple")
        #expect(colors.first?["signal"] as? String == "override")
        let executable = try #require(colors.first?["executable"] as? Bool)
        #expect(!executable)
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await FeatureFlags.withAdr004MutationSagaForTests(true) {
                await ProjectDispatcher.handle(command: "organize_plan", params: [
                    "snapshot_id": .string(s.snapshot), "rename_only": .bool(true), "overrides": .array([entry])
                ], router: ChannelRouter(), cache: s.cache, targetRegistry: s.registry)
            }
        }
        let refused = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(refused["plan_id"] == nil)
        #expect(sharedToolText(result).contains("invalid_params"))
        let attempted = try #require(refused["write_attempted"] as? Bool)
        #expect(!attempted)
    }

    @Test func colorOnlyDoesNotReclassifyOrGrantEligibility() throws {
        func entry(_ ref: String, _ color: Value) -> Value {
            .object(["target_ref": .string(ref), "color": color])
        }
        for bad in [Value.int(3), .string(""), .string("Purple"), .string("unknown")] {
            #expect(SessionOrganizePlanner.parseOverrides(.array([entry("trk_0", bad)])) == nil)
        }
        let overrides = try #require(SessionOrganizePlanner.parseOverrides(.array([
            entry("trk_0", .string("red")), entry("trk_1", .string("green"))
        ])))
        let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
            inputs: [input(0, "Audio 1"), input(1, "Output", .master)], overrides: overrides)
        #expect(plan["unclassified_count"] as? Int == 1)
        #expect(plan["unmatched_overrides"] as? [String] == ["trk_1"])
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.count == 1)
        #expect(steps.first?["target_ref"] as? String == "trk_0")
        #expect(steps.first?["color"] as? String == "red")
        #expect(steps.first?["group"] as? String == "other")
    }

    @Test func renameOnlyRetainsExactlyTheCanonicalPreview() async throws {
        let s = try await Self.labelledInspection()
        let ref = try #require(s.refs.first)
        let name = "Kick"
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await FeatureFlags.withAdr004MutationSagaForTests(true) {
                await ProjectDispatcher.handle(command: "organize_plan", params: [
                    "snapshot_id": .string(s.snapshot), "rename_only": .bool(true),
                    "overrides": .array([.object(["target_ref": .string(ref), "name": .string(name)])])
                ], router: ChannelRouter(), cache: s.cache, targetRegistry: s.registry)
            }
        }
        let json = sharedToolText(result)
        let preview = try #require(sharedJSONObject(json))
        let id = try #require(preview["plan_id"] as? String)
        let digest = try #require(preview["digest"] as? String)
        #expect(await s.cache.retainedRepairPlan(id: id, digest: digest) == json)
        #expect(await s.cache.retainedRepairPlan(id: id, digest: digest + "0") == nil)
        let steps = try #require(preview["steps"] as? [[String: Any]])
        #expect(steps.count == 1)
        #expect(steps.first?["kind"] as? String == "name")
        #expect(steps.first?["target_ref"] as? String == ref)
        #expect((steps.first?["after"] as? [String: Any])?["name"] as? String == name)
        let executable = try #require(preview["executable"] as? Bool)
        #expect(executable, "Blocked: \(preview["reasons"] ?? [])")
        let readOnly = try #require(preview["read_only"] as? Bool)
        let confirmation = try #require(preview["requires_plan_confirmation"] as? Bool)
        #expect(readOnly && confirmation)
    }

    @Test func renameIntentNeverDropsAnInvalidChangeOrUnmatchedOverride() {
        let good: [String: Any] = ["kind": "rename", "target_ref": "trk_a", "to": "A", "executable": true]
        var bad = good
        bad["target_ref"] = "trk_b"
        bad["executable"] = false
        for (steps, unmatched) in [([good, bad], [String]()), ([good], ["trk_c"]), ([], [])] {
            let plan: [String: Any] = ["steps": steps, "unmatched_overrides": unmatched]
            #expect(SessionOrganizePlanner.renameIntent(plan, projectRef: "prj_example") == nil)
        }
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
