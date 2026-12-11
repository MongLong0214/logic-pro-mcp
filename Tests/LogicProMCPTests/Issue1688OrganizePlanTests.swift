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
        // vocals, drums, bass, guitars fill positions 0,2,3,4; "Audio 14" keeps position 1.
        #expect(replay(start, steps) == ["trk_3", "trk_1", "trk_2", "trk_4", "trk_0"])
        #expect(plan["planned_order"] as? [String] == ["trk_3", "trk_1", "trk_2", "trk_4", "trk_0"])
    }

    @Test("a stack header or unread stack state withholds every move")
    func stacksWithholdMoves() {
        for stack in [true, nil] as [Bool?] {
            let plan = SessionOrganizePlanner.plan(snapshotID: "s", projectRef: nil,
                inputs: [input(0, "Bass"), input(1, "Vox"), input(2, "Group", stack: stack)], overrides: [])
            let steps = plan["steps"] as? [[String: Any]] ?? []
            #expect(!steps.contains { $0["kind"] as? String == "move" })
            #expect(plan["moves_withheld"] is String)
        }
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
