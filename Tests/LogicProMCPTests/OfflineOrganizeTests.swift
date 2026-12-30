import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1688, #969, #970, #971: a closed project organized in one call, on a synthetic stream laid
/// out as Logic 13 saves are, and on Logic's own saves when `LPM_LOGIC13_FIXTURE` is set.
@Suite("Offline organize")
struct OfflineOrganizeTests {
    typealias Create = Issue1906OfflineTrackCreateTests
    typealias Edit = Issue1906OfflineTracksEditTests
    typealias Base = Issue1906OfflineEditorTests

    /// `names` as audio tracks at the top level, Output, Master, a bus after Master and no `Sub` strip.
    static let unusedBus: [UInt8] = [0xEE, 0, 0, 0, 0, 0, 0x80, 0, 0x80, 5, 0, 0, 0, 0, 0, 0]

    /// With `aux`, also `Input 1-2` and an unused `Aux 1`, as a summing stack needs them.
    static func projectBytes(_ names: [String], aux: Bool = false, patches: [Int: (folder: String, name: String)] = [:]) -> [UInt8] {
        let rec = Create.rec, put = LogicProjectData.put32
        func uuid(_ n: Int) -> [UInt8] { [UInt8(n & 0xFF), UInt8(n >> 8)] + [UInt8](repeating: 0x5A, count: 14) }
        func channel(_ label: String, _ own: Int, out: Bool = true) -> [UInt8] {
            var p = Edit.channel(label, own: own, dest: out ? 553 : nil)
            let e = p.count
            p.replaceSubrange((e - 48)..<(e - 32), with: uuid(own))
            if out { p.replaceSubrange((e - 32)..<(e - 16), with: uuid(553)) }
            return p
        }
        func object(_ name: String, _ id: Int, bound: Int, kind: UInt8) -> [UInt8] {
            var o = Create.trackObject(name, id: id, bound: bound, kind: kind)
            o.replaceSubrange((o.count - 16)..<o.count, with: uuid(bound))
            put(&o, 82, 1000 + id)
            o[86] = 0x42
            LogicProjectData.put16(&o, 158 + 2 + name.utf8.count + name.utf8.count % 2, bound + 1)
            return o
        }
        func word(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        let ids = names.indices.map { 40 + 4 * $0 }, outputID = 40 + 4 * names.count
        let lastSlot = 20 + 4 * (names.count - 1)
        var gnos = [UInt8](repeating: 0, count: 920)
        for id in ids + [outputID] { gnos += word(0x14) + word(id) + uuid(3000 + id) }
        for s in stride(from: 0, through: lastSlot, by: 4) { gnos += word(0x17) + word(s) + uuid(5000 + s) }
        for id in ids + [outputID] { gnos += word(0x14) + word(id) + uuid(3000 + id)[0..<8] }
        for s in stride(from: 0, through: lastSlot, by: 4) { gnos += word(0x17) + word(s) + uuid(5000 + s)[0..<8] }
        var body = rec("gnoS", 0, 0xFFFF, 3, 0, gnos)
        body += rec("nCuA", 0, 0xFFFF, 1, 0, Edit.countRecord(inputs: 8))
        for k in names.indices {
            body += rec("OCuA", k + 1, 0xFFFF, 7, 0, channel("Audio \(k + 1)", k + 1))
            if let patch = patches[k + 1] {       // the reference Logic keeps to the Library setting a strip was loaded from
                var p = [UInt8](repeating: 0, count: 192)
                put(&p, 0, 196); put(&p, 4, 5)
                p.replaceSubrange(16..<(16 + patch.name.utf8.count), with: Array(patch.name.utf8))
                p.replaceSubrange(80..<(80 + patch.folder.utf8.count), with: Array(patch.folder.utf8))
                body += rec("UCuA", k + 1, 14, 5, 0, p)
            }
        }
        body += rec("OCuA", 553, 0xFFFF, 7, 0, channel("Output 1-2", 553, out: false))
        if aux {
            var stub = channel("Aux 1", 700, out: false)
            stub[24] = 0; stub[25] = 0
            body += rec("OCuA", 600, 0xFFFF, 7, 0, channel("Input 1-2", 600, out: false)) + rec("OCuA", 700, 0xFFFF, 7, 0, stub)
        }
        body += rec("OCuA", 900, 0xFFFF, 7, 0, channel("Master", 900, out: false))
        var bus = channel("Bus 1", 901, out: false)
        // The id of a bus nothing has used yet, as every bus of a new Logic project has it.
        if aux { bus.replaceSubrange((bus.count - 48)..<(bus.count - 32), with: Self.unusedBus) }
        body += rec("OCuA", 901, 0xFFFF, 7, 0, bus)
        for (k, name) in names.enumerated() { body += rec("ivnE", 0, 0xFFFF, 12, ids[k], object(name, ids[k], bound: k + 1, kind: 9)) }
        body += rec("ivnE", 0, 0xFFFF, 12, outputID, object("Output", outputID, bound: 553, kind: 0))
        var song = [UInt8](repeating: 0, count: 300)
        put(&song, 300 - 269, (names.count + 1) * 60)
        body += rec("qeSM", 0, 0xFFFF, 1, 0, song) + rec("karT", 0, 0xFFFF, 1, 0, [])
        for (k, id) in (ids + [outputID]).enumerated() {
            body += rec("karT", 0, k, 1, 0, Create.row(object: id, depth: 0, type: 0x07, uuid: 100 + k))
        }
        body += rec("karT", 0, 0xFFFF, 1, 0, []) + rec("qSvE", 0, 0xFFFF, 1, 0, [UInt8](repeating: 0, count: 16))
        var table: [UInt8] = []
        for (k, id) in ids.enumerated() {
            let slot = 20 + 4 * k
            var q = [UInt8](repeating: 0, count: 345)
            put(&q, 8, k + 1)
            q[39] = 9
            LogicProjectData.put16(&q, 234, id)
            LogicProjectData.put16(&q, 242, -(k + 1))
            body += rec("qeSM", 0, 0xFFFF, 1, slot, q) + rec("karT", 0, 0xFFFF, 1, slot, [])
            body += rec("qSvE", k + 1, 0xFFFF, 1, slot, [UInt8](repeating: 0x0F, count: 16))
            var e = [UInt8](repeating: 0, count: 80)
            put(&e, 16, id)
            e[20] = UInt8(k + 1)
            LogicProjectData.put16(&e, 32, slot)
            table += e
        }
        body += rec("qSvE", 0, 0xFFFF, 1, 0, table + [UInt8](repeating: 0, count: 16)) + rec("karT", 0, 0xFFFF, 1, 0, [])
        for (k, id) in (ids + [outputID, outputID + 4]).enumerated() {
            body += rec("karT", 0, k, 1, 0, Create.row(object: id, depth: 0, type: 0x07, uuid: 400 + k))
        }
        body += rec("karT", 0, 0xFFFF, 1, 0, [])
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(2514 & 0xFF); head[5] = UInt8(2514 >> 8)
        put(&head, 0x10, body.count)
        return head + body
    }

    /// Mixed kinds, one unknown in every ten.
    static func session(_ count: Int) -> [String] {
        let kinds = ["Pad", "Kick", "Lead_Vox", "Bass", "Gitarre", "피아노", "Violin", "Riser", "Snare", "Take"]
        return (0..<count).map { "\(kinds[$0 % 10]) \($0 / 10 + 1)" + ($0 % 10 == 2 ? ".wav" : "") }
    }

    static func call(_ command: String, _ params: [String: Value], logic: Base.FakeLogic = .init()) async throws -> [String: Any] {
        let out = await ProjectDispatcher.handle(command: command, params: params, router: ChannelRouter(), cache: StateCache(),
                                                 offlineSession: logic.session())
        return try #require(sharedJSONObject(sharedToolText(out)))
    }

    /// `apply` as a client passes it on, with a destination and the confirmation.
    static func applying(_ plan: [String: Any], to destination: URL) throws -> [String: Value] {
        let apply = try #require(plan["apply"] as? [String: Any])
        var params = try JSONDecoder().decode([String: Value].self, from: JSONSerialization.data(withJSONObject: apply))
        params["destination"] = .string(destination.path)
        params["confirmed"] = .bool(true)
        return params
    }

    @Test func ambiguousPeerDoesNotBlockBoundRename() throws {
        var data = try LogicProjectData(bytes: Self.projectBytes(["Kick_01.wav", "Bass", "Pad"]))
        let second = try data.trackObject(forChannel: "Audio 2")
        let third = try data.trackObject(forChannel: "Audio 3")
        LogicProjectData.put32(&data.bytes, third.record.payload + 16, second.objectID)
        let plan = try OfflineOrganize.plan(data, options: .init(steps: [.name]))
        #expect(plan.steps.map(\.channels) == [["Audio 1"]])
        #expect(plan.result[1].channel == nil)
        #expect(plan.result[1].color == nil)
        let reasons = plan.json["left_alone"]?.arrayValue?.compactMap { $0.objectValue?["reason"]?.stringValue } ?? []
        #expect(reasons.contains("track object unread: multiple Environment records for one arrange row"))
        let override = OfflineOrganize.Override(channel: "Audio 3", group: nil, name: "Lead", color: nil)
        #expect(throws: LogicProjectData.Failure.self) {
            try OfflineOrganize.plan(data, options: .init(overrides: [override], steps: [.name]))
        }
    }

    @Test func explicitNameClassifiesWithoutAutomaticCleaning() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Audio 14", "Kick_1.wav"]))
        let options = OfflineOrganize.Options(overrides: [
            .init(channel: "Audio 1", group: nil, name: "Lead Vox", color: nil)
        ], steps: [.color])
        let rows = try OfflineOrganize.plan(data, options: options).result
        #expect(rows.map(\.name) == ["Lead Vox", "Kick_1.wav"])
        #expect(rows.first?.color == 73)
    }

    @Test func finalNamesPermitSwapsAndExistingTwins() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Kick", "Bass", "Pad", "Pad", "Vox.wav"]))
        var options = OfflineOrganize.Options(overrides: [
            .init(channel: "Audio 1", group: nil, name: "Bass", color: nil),
            .init(channel: "Audio 2", group: nil, name: "Kick", color: nil)
        ], steps: [.name])
        #expect(try OfflineOrganize.plan(data, options: options).result.map(\.name) == ["Bass", "Kick", "Pad", "Pad", "Vox"])
        options.overrides[0] = .init(channel: "Audio 1", group: nil, name: "Vox", color: nil)
        #expect(throws: SessionOrganizePlanner.DuplicateNames.self) {
            try OfflineOrganize.plan(data, options: options)
        }
    }

    @Test func explicitOtherStillCleansName() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Kick_01.wav", "Take_02.wav"]))
        let options = OfflineOrganize.Options(overrides: [
            .init(channel: "Audio 1", group: .other, name: nil, color: nil)
        ], steps: [.name])
        #expect(try OfflineOrganize.plan(data, options: options).result.map(\.name) == ["Kick 01", "Take_02.wav"])
    }

    @Test func cancelledOrganizeReachesDetachedWorker() async {
        let observed = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "offline_edit",
                commandParams: ["mode": .string("organize"), "organize_plan": .object([:])]) {
                toolTextResult(Task.isCancelled ? "cancelled" : "running")
            }
            return sharedToolText(result)
        }.value
        #expect(observed == "cancelled")
    }

    @Test(arguments: ["before", "open", "round"])
    func verificationFailure(stage: String) async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes(["Kick_01.wav", "Vox"]))
        let dest = dir.appendingPathComponent("Copy.logicx")
        let preview = try await Self.call("organize_plan", ["path": .string(src.path)])
        let params = try Self.applying(preview, to: dest)
        let request = try OfflineOrganize.request(source: src.path, destination: dest.path, applying: params["organize_plan"])
        let logic = Base.FakeLogic()
        var session = logic.session()
        if stage == "before" { session.openDocuments = { withUnsafeCurrentTask { $0?.cancel() }; return [] } }
        if stage == "open" { session.open = { _ in false } }
        if stage == "round" {
            let close = session.close
            session.close = { path in
                let result = await close(path)
                withUnsafeCurrentTask { $0?.cancel() }
                return result
            }
        }
        let bound = session
        let statuses = await Task {
            let out = await OfflineProjectEditor.runGated(request, session: bound)
            let body = out.json["organize"] as? [String: Any]
            let steps = body?["step_status"] as? [[String: Any]]
            return (out.success, steps?.compactMap { $0["status"] as? String } ?? [])
        }.value
        #expect(!statuses.0)
        #expect(!statuses.1.isEmpty)
        #expect(Set(statuses.1) == [stage == "before" ? "not_run" : "residual"])
        #expect((stage != "before") ? FileManager.default.fileExists(atPath: dest.path) : !FileManager.default.fileExists(atPath: dest.path))
        if stage == "round" { #expect(logic.log == ["open", "save", "close"]) }
    }

    @Test func redirectedBundleIsStale() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let fm = FileManager.default
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes(["Kick_01.wav", "Vox"]))
        let other = dir.appendingPathComponent("Other.logicx"), link = dir.appendingPathComponent("Link.logicx")
        try fm.copyItem(at: src, to: other)
        try fm.createSymbolicLink(at: link, withDestinationURL: src)
        let preview = try await Self.call("organize_plan", ["path": .string(link.path)])
        let params = try Self.applying(preview, to: dir.appendingPathComponent("Out.logicx"))
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        #expect(try await Self.call("offline_edit", params)["error"] as? String == "stale_snapshot")
    }

    @Test func independentStackReceipts() throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        var data = try LogicProjectData(bytes: Self.projectBytes(["Kick", "Vox", "Snare", "Vox 2"]))
        let plan = try OfflineOrganize.plan(data, options: .init())
        for op in plan.operations { try op.apply(to: &data) }
        let run = try data.arrangeRun()
        let path = try Base.makeProject(in: dir, bytes: data.bytes).path
        let position = data.records[run[2]].payload
        data.bytes[position + 24] ^= 1
        try Data(data.bytes).write(to: try OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path)))
        #expect(!OfflineOrganize.readback(plan, path: path).matches)
        data.bytes[position + 24] ^= 1
        data.bytes[position + 14] = 0
        try Data(data.bytes).write(to: try OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path)))
        let result = OfflineOrganize.readback(plan, path: path)
        let steps = try #require(result.json["step_status"] as? [[String: Any]])
        let moves = steps.filter { ($0["id"] as? String)?.hasPrefix("order-") == true }
        #expect(moves.contains { $0["status"] as? String == "residual" })
        let stacks = steps.filter { ($0["id"] as? String)?.hasPrefix("stack-") == true }
        #expect(stacks.compactMap { $0["status"] as? String } == ["failed", "residual"])
    }

    @Test func unclassifiedCleanupAndExplicitOverrides() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Take_14.wav", "Take_15.wav", "Take_16.wav"]))
        let plan = try OfflineOrganize.plan(data, options: .init(overrides: [
            .init(channel: "Audio 2", group: nil, name: nil, color: 24),
            .init(channel: "Audio 3", group: nil, name: "Room", color: nil)
        ]))
        #expect(plan.result.map(\.name) == ["Take_14.wav", "Take_15.wav", "Room"])
        #expect(plan.steps.map(\.channels) == [["Audio 3"], ["Audio 2"]])
    }

    @Test func byteExactReadbackAndUnchangedOptions() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Vox.wav", "Take"]))
        let first = try OfflineOrganize.plan(data, options: .init())
        let second = try OfflineOrganize.plan(data, options: .init(steps: [.name, .color]))
        #expect(first.steps == second.steps)
        #expect(first.digest != second.digest)
        typealias Row = OfflineOrganize.Row
        #expect(Row(name: "Café", channel: "Audio 1", color: 16, depth: 0)
                != Row(name: "Cafe\u{301}", channel: "Audio 1", color: 16, depth: 0))
    }

    @Test func interruptedReadbackReportsEffectsLeftInCopy() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let data = try LogicProjectData(bytes: Self.projectBytes(["Vox.wav", "Vox 2", "Kick"]))
        let plan = try OfflineOrganize.plan(data, options: .init())
        var edited = data
        for op in plan.operations { try op.apply(to: &edited) }
        let path = try Base.makeProject(in: dir, bytes: edited.bytes).path
        #expect(OfflineOrganize.readback(plan, path: path).matches)
        let states = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let report = OfflineOrganize.readback(plan, path: path)
            let steps = report.json["step_status"] as? [[String: Any]]
            return steps?.compactMap { $0["status"] as? String }
        }.value
        #expect(states == plan.steps.map { _ in "residual" })
    }

    @Test func replacedPhysicalTargetFailsReadback() throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let data = try LogicProjectData(bytes: Self.projectBytes(["Vox.wav", "Take"]))
        let plan = try OfflineOrganize.plan(data, options: .init())
        var edited = data
        for op in plan.operations { try op.apply(to: &edited) }
        let object = try edited.trackObject(forChannel: "Audio 1")
        let channel = try #require(edited.records.first { $0.tag == "OCuA" && $0.owner == 1 })
        edited.bytes[object.record.end - 1] ^= 1
        edited.bytes[channel.end - 33] ^= 1
        let path = try Base.makeProject(in: dir, bytes: edited.bytes).path
        #expect(try OfflineOrganize.rows(edited).map(\.json) == plan.result.map(\.json))
        #expect(!OfflineOrganize.readback(plan, path: path).matches)
    }

    @Test func changesDetailDoesNotChangeApproval() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let source = try Base.makeProject(in: dir, bytes: Self.projectBytes(["Take", "Kick.wav", "Bass"]))
        let args: [String: Value] = ["path": .string(source.path), "steps": .array([.string("name")])]
        let full = try await Self.call("organize_plan", args)
        let short = try await Self.call("organize_plan", args.merging(["detail": .string("changes")]) { _, new in new })
        #expect(short["digest"] as? String == full["digest"] as? String)
        #expect((short["tracks"] as? [[String: Any]])?.count == 1)
        #expect((short["summary"] as? [String: Int])?["changed"] == 1)
        #expect(short["expires_in_seconds"] == nil)
    }

    @Test func projectSwitchAndRetry() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let source = try Base.makeProject(in: dir, bytes: Self.projectBytes(["Vox.wav", "Vox 2", "Kick"]))
        let other = dir.appendingPathComponent("Other.logicx")
        try FileManager.default.copyItem(at: source, to: other)
        let destination = dir.appendingPathComponent("Result.logicx")
        let preview = try await Self.call("organize_plan", ["path": .string(source.path)])
        let params = try Self.applying(preview, to: destination)
        var switched = params
        switched["source"] = .string(other.path)
        let logic = Base.FakeLogic()
        #expect(try await Self.call("offline_edit", switched, logic: logic)["error"] as? String == "stale_snapshot")
        #expect(logic.log.isEmpty)
        #expect(try await Self.call("offline_edit", params, logic: logic)["state"] as? String == "A")
        let bytes = try OfflineProjectEditor.load(destination).bytes
        let calls = logic.log
        _ = try await Self.call("offline_edit", params, logic: logic)
        #expect(logic.log == calls)
        #expect(try OfflineProjectEditor.load(destination).bytes == bytes)
    }

    @Test func instrumentEvidenceStaysWithItsStrip() throws {
        var bytes = Self.projectBytes(["Take_1.wav", "Take_2.wav", "Take_3.wav"])
        let source = try LogicProjectData(bytes: bytes)
        let first = OfflinePlugins.slotIndexBase(OfflinePlugins.records(bytes))
        for owner in 1...3 {
            let record = try #require(source.records.first { $0.tag == "OCuA" && $0.owner == owner })
            let offset = record.payload + 60
            bytes.replaceSubrange(offset..<(offset + 7), with: Array("Inst \(owner)".utf8) + [0])
            var slot = [UInt8](repeating: 0, count: 200)
            slot[4] = 1
            slot[151] = 8
            slot.replaceSubrange(120..<131, with: "Studio Bass".utf8)
            slot.replaceSubrange(132..<136, with: (owner == 1 ? "MELC" : "ekaF").utf8)
            slot.replaceSubrange(140..<144, with: "rWnI".utf8)
            if owner == 1 {
                LogicProjectData.put32(&slot, 136, 5)
            } else {
                let preset = ["manufacturer": owner == 2 ? 0x46616B65 : 0x41424344,
                              "type": 0x61756D75, "subtype": 0x496E5772]
                slot += try PropertyListSerialization.data(fromPropertyList: preset, format: .xml, options: 0)
            }
            bytes += Create.rec("UCuA", owner: owner, key: first, ver: 5, slot)
        }
        LogicProjectData.put32(&bytes, 16, bytes.count - 24)
        let plan = try OfflineOrganize.plan(LogicProjectData(bytes: bytes), options: .init(steps: [.name]))
        guard case .array(let tracks)? = plan.json["tracks"] else { Issue.record("no tracks"); return }
        #expect(tracks.compactMap { $0.objectValue?["signal"]?.stringValue } == ["instrument", "none", "none"])
        #expect(tracks[1].objectValue?["instrument_component"]?.objectValue?["manufacturer"] == .string("Fake"))
        #expect(tracks[2].objectValue?["instrument_component"] == .null)
        #expect(tracks[2].objectValue?["instrument_component_unread"]?.stringValue != nil)
        #expect(plan.steps.map(\.channels) == [["Inst 1"]])
    }

    @Test func componentEvidenceRequiresExactCode() {
        #expect(OfflineOrganize.component(.au(type: "aumu", subtype: "InWr", manufacturer: "Fake")) ==
                .object(["type": .string("aumu"), "subtype": .string("InWr"), "manufacturer": .string("Fake")]))
        #expect(OfflineOrganize.component(.au(type: "aufx", subtype: "InWr", manufacturer: "Fake")) == nil)
        #expect(OfflineOrganize.instrumentName(.coded("InWr", 5)) == "Studio Bass")
        #expect(OfflineOrganize.instrumentName(.coded("InWr", nil)) == nil)
        #expect(OfflineOrganize.component(.nativeType(213)) == .object(["manufacturer": .string("EMAG"), "code": .string("213")]))
        for (type, group) in [(213, "keys"), (216, "keys"), (223, "keys"), (238, "drums"), (281, "drums")] {
            let name = OfflineOrganize.instrumentName(.nativeType(type))
            #expect(name.flatMap { OfflineOrganize.instrumentGroup[$0]?.rawValue } == group)
            #expect(OfflineOrganize.instrumentName(.nativeType(type + 1)) == nil)
        }
        #expect(OfflineOrganize.instrumentName(.au(type: "aumu", subtype: "InWr", manufacturer: "Fake")) == nil)
    }

    @Test("30 and 60 tracks: the dry run is what the copy holds; the original is untouched", arguments: [30, 60])
    func wholeSession(count: Int) async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let names = Self.session(count), bytes = Self.projectBytes(names)
        let source = try Base.makeProject(in: dir, bytes: bytes), copy = dir.appendingPathComponent("Organized.logicx")
        let plan = try await Self.call("organize_plan", ["path": .string(source.path)])
        #expect(plan["track_count"] as? Int == count)
        #expect(plan["unclassified_count"] as? Int == count / 10)
        let steps = try #require(plan["steps"] as? [[String: Any]])
        #expect(steps.filter { $0["reason"] != nil }.isEmpty)
        #expect(Set(steps.compactMap { $0["kind"] as? String }) == ["name", "color", "order", "stack"])
        let logic = Base.FakeLogic()
        let done = try await Self.call("offline_edit", try Self.applying(plan, to: copy), logic: logic)
        #expect(done["state"] as? String == "A", "\(done["hint"] ?? "")")
        let organize = try #require(done["organize"] as? [String: Any])
        let matches = try #require(organize["matches_plan"] as? Bool)
        #expect(matches)
        #expect((organize["steps_in_file"] as? [String])?.count == steps.count)
        #expect((organize["step_status"] as? [[String: Any]])?.compactMap { $0["status"] as? String } == steps.map { _ in "done" })
        let notInFile = try #require(organize["steps_not_in_file"] as? [Any])
        #expect(notInFile.isEmpty)
        #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
        #expect(try OfflineProjectEditor.load(source).bytes == bytes)

        let data = try OfflineProjectEditor.load(copy), rows = try OfflineOrganize.rows(data)
        #expect(rows.count == count + 8)
        #expect(rows.filter { $0.depth == 0 && ($0.channel ?? "").hasPrefix("Sub ") }.map(\.name)
            == ["Vocals", "Drums", "Bass", "Guitars", "Keys", "Orchestral", "Synths", "FX"])
        #expect(rows.first { $0.name == "Lead Vox 1" }?.color == 73)
        #expect(rows.first { $0.name == "Vocals" }?.color == 73)
        // What it does not know keeps name, color and level.
        #expect(rows.filter { $0.name.hasPrefix("Take") }.allSatisfy { $0.depth == 0 && $0.color == 16 })
        // Eight strips went in after Master: the bus behind it moved up, the count follows.
        #expect(data.routedChannels().first { $0.label == "Bus 1" }?.owner == 909)
        #expect(data.routedChannels().filter { $0.label.hasPrefix("Sub ") }.map(\.label) == (1...8).map { "Sub \($0)" })
        let nCuA = try #require(data.records.first { $0.tag == "nCuA" })
        #expect(LogicProjectData.u16(data.bytes, nCuA.payload + 26) == 12 && LogicProjectData.u16(data.bytes, nCuA.payload + 40) == 8)

        // A second plan on the result has nothing left to do, and the same apply cannot run twice.
        let again = try await Self.call("organize_plan", ["path": .string(copy.path)])
        let againSteps = try #require(again["steps"] as? [Any])
        #expect(againSteps.isEmpty)
        let repeated = try await Self.call("offline_edit", try Self.applying(plan, to: copy))
        #expect(repeated["error"] as? String == "invalid_params")
        let wrote = try #require(repeated["write_attempted"] as? Bool)
        #expect(!wrote)
    }

    @Test("a changed file, a changed option or a changed digest is stale; nothing is written")
    func stale() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let bytes = Self.projectBytes(["Bass", "Vox", "Kick"])
        let source = try Base.makeProject(in: dir, bytes: bytes), copy = dir.appendingPathComponent("E.logicx")
        let plan = try await Self.call("organize_plan", ["path": .string(source.path)])
        var other = try Self.applying(plan, to: copy)
        guard case .object(var object)? = other["organize_plan"] else { Issue.record("no organize_plan"); return }
        object["steps"] = .array([.string("name"), .string("color")])
        other["organize_plan"] = .object(object)
        #expect(try await Self.call("offline_edit", other)["error"] as? String == "stale_snapshot")
        var changed = try LogicProjectData(bytes: bytes)
        try changed.setFader("Audio 1", decibels: -3)
        try Data(changed.bytes).write(to: try OfflineProjectEditor.projectDataURL(source))
        let logic = Base.FakeLogic()
        let refused = try await Self.call("offline_edit", try Self.applying(plan, to: copy), logic: logic)
        #expect(refused["error"] as? String == "stale_snapshot" && refused["state"] as? String == "C")
        #expect(logic.log.isEmpty && !FileManager.default.fileExists(atPath: copy.path))

        // The file changes between the check and the edit.
        let request = try OfflineOrganize.request(source: source.path, destination: copy.path, applying: .object([
            "digest": .string(try OfflineOrganize.plan(changed, options: .init(), source: source.path).digest)]))
        try Data(bytes).write(to: try OfflineProjectEditor.projectDataURL(source))
        let raced = await OfflineProjectEditor.runGated(request, session: logic.session())
        let racedOrganize = try #require(raced.json["organize"] as? [String: Any])
        let racedStatus = try #require(racedOrganize["step_status"] as? [[String: Any]])
        #expect(racedStatus.allSatisfy { $0["status"] as? String == "not_run" })
        #expect(raced.json["error"] as? String == "stale_snapshot" && !FileManager.default.fileExists(atPath: copy.path))
    }

    @Test("Logic's save that takes a track out of its stack or changes the order is State C")
    func lostStack() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let bytes = Self.projectBytes(["Bass", "Vox", "Vox 2", "Take"])
        let source = try Base.makeProject(in: dir, bytes: bytes)
        let plan = try await Self.call("organize_plan", ["path": .string(source.path)])
        let damages: [(inout LogicProjectData) throws -> Void] = [{ d in
            // The second member's row back at the top level: same order, other membership.
            let run = try d.arrangeRun()
            let row = try #require(run.last { d.bytes[d.records[$0].payload + 14] == 1 })
            d.bytes[d.records[row].payload + 14] = 0
        }, { d in try d.moveTrack("Audio 3", before: "Audio 2") }]
        for (n, damage) in damages.enumerated() {
            let logic = Base.FakeLogic()
            logic.resave = { raw in
                guard var d = try? LogicProjectData(bytes: raw) else { return raw }
                do { try damage(&d) } catch { Issue.record("\(error)") }
                return d.bytes
            }
            let out = try await Self.call("offline_edit", try Self.applying(plan, to: dir.appendingPathComponent("E\(n).logicx")), logic: logic)
            #expect(out["state"] as? String == "C" && out["error"] as? String == "readback_mismatch")
            let organize = try #require(out["organize"] as? [String: Any])
            let matches = try #require(organize["matches_plan"] as? Bool)
            #expect(!matches)
            let notInFile = try #require(organize["steps_not_in_file"] as? [Any])
            #expect(!notInFile.isEmpty)
            let stepStatus = try #require(organize["step_status"] as? [[String: Any]])
            #expect(stepStatus.contains { $0["status"] as? String == "failed" })
            #expect(stepStatus.contains { $0["status"] as? String == "residual" })
        }
    }

    @Test func groupPreferences() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Vox", "Kick", "Take"]))
        let options = try OfflineOrganize.parseOptions(["group_order": .array([.string("drums")]),
            "group_colors": .object(["vocals": .int(11), "drums": .string("yellow"), "other": .int(96)]),
            "overrides": .array([.object(["channel": .string("Audio 2"), "color": .int(245)])])])
        let plan = try OfflineOrganize.plan(data, options: options)
        #expect(plan.result.map(\.color) == [245, 11, 96])
        #expect(options.palette["drums"] == 77)
        let invalid: [[String: Value]] = [
            ["group_order": .array([.string("other")])], ["group_order": .array([.string("bad")])],
            ["group_order": .array([.string("bass"), .string("bass")])],
            ["group_order": .array([]), "steps": .array([.string("color")])],
            ["group_colors": .object([:]), "steps": .array([.string("name")])],
            ["group_colors": .object(["bad": .int(2)])],
        ] + [Value.int(0), .int(97), .double(1.5)].map { ["group_colors": .object(["bass": $0])] }
        for params in invalid {
            #expect(throws: LogicProjectData.Failure.self) { try OfflineOrganize.parseOptions(params) }
        }
    }

    @Test(arguments: [true, false])
    func oldStacksKeepRawNamesAndColors(summing: Bool) throws {
        var data = try LogicProjectData(bytes: Self.projectBytes(["Kick_01.wav", "Snare_02.wav", "Audio 3"], aux: true))
        try data.createTrackStack(name: "Drums", members: ["Audio 1", "Audio 2"], summing: summing)
        let before = try OfflineOrganize.rows(data)
        let plan = try OfflineOrganize.plan(data, options: .init())
        #expect(plan.steps.isEmpty)
        #expect(plan.result == before)
        let color = try OfflineOrganize.plan(data, options: .init(overrides: [
            .init(channel: "Audio 1", group: nil, name: nil, color: 45)]))
        #expect(color.steps.map(\.kind) == [.color])
        #expect(color.result.map(\.name) == before.map(\.name))
        #expect(color.result.map(\.depth) == before.map(\.depth))
    }

    @Test func excludedAndOldMembers() throws {
        let data = try LogicProjectData(bytes: Create.addProjectBytes())
        let kept = try OfflineOrganize.plan(data, options: .init(exclude: ["Audio 1"]))
        #expect(kept.steps.isEmpty)
        let changed = try OfflineOrganize.plan(data, options: .init(overrides: [
            .init(channel: "Audio 2", group: .drums, name: "Kick", color: nil)], exclude: ["Audio 1"]))
        #expect(changed.steps.map(\.kind) == [.name])
        #expect(throws: LogicProjectData.Failure.self) { try OfflineOrganize.plan(data, options: .init(exclude: ["missing"])) }
        for list in [["Audio 1"], ["Audio 2", "Audio 2"]] {
            #expect(throws: LogicProjectData.Failure.self) {
                try OfflineOrganize.parseOptions(["exclude": .array(list.map(Value.string)),
                    "overrides": .array([.object(["channel": .string("Audio 1"), "color": .int(11)])])])
            }
        }
    }

    @Test("an exact order works at the top level and inside a stack; an existing stack is kept whole")
    func exactOrder() throws {
        let data = try LogicProjectData(bytes: Create.addProjectBytes())     // Audio 1, Drums (Sub 1) { Inst 1, Audio 2 }
        let plan = try OfflineOrganize.plan(data, options: .init(order: ["Audio 2", "Inst 1", "Sub 1", "Audio 1"], steps: [.order]))
        #expect(plan.steps.allSatisfy { $0.reason == nil })
        #expect(plan.result.map(\.channel) == ["Sub 1", "Audio 2", "Inst 1", "Audio 1"])
        #expect(plan.result.map(\.depth) == [0, 1, 1, 0])
        let byGroup = try OfflineOrganize.plan(data, options: .init())
        #expect(!byGroup.steps.contains { $0.kind == .order || $0.kind == .stack })
        #expect(throws: LogicProjectData.Failure.self) { try OfflineOrganize.plan(data, options: .init(order: ["Audio 9"])) }
    }

    @Test("moves reach every order and touch only the listed items")
    func moves() {
        for wanted in [[3, 0, 4], [4, 3, 2, 1, 0], [0, 1, 2], [2], []] {
            var expected = Array(0..<6)
            for (place, item) in zip(wanted.sorted(), wanted) { expected[place] = item }
            var list = Array(0..<6)
            for m in OfflineOrganize.moves(count: 6, wanted: wanted) {
                #expect(wanted.contains(m.item))
                list.removeAll { $0 == m.item }
                let at = list.firstIndex(of: m.anchor)!
                list.insert(m.item, at: m.before ? at : at + 1)
            }
            #expect(list == expected)
        }
    }

    @Test("overrides decide name, group and color; a cleaned name that is taken already is not written")
    func overrides() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Take", "Vox.wav", "Vox 2", "Bass"]))
        let options = try OfflineOrganize.parseOptions(["overrides": .array([
            .object(["channel": .string("Audio 1"), "group": .string("bass"), "name": .string("Sub"), "color": .string("pink")]),
        ])])
        let plan = try OfflineOrganize.plan(data, options: options)
        let first = try #require(plan.result.first { $0.channel == "Audio 1" })
        #expect(first.name == "Sub" && first.color == 24 && first.depth == 1)
        #expect(plan.result.first { $0.channel == "Audio 2" }?.name == "Vox")
        let duplicate = try LogicProjectData(bytes: Self.projectBytes(["Take", "Vox.wav", "Vox", "Bass"]))
        #expect(throws: SessionOrganizePlanner.DuplicateNames.self) {
            try OfflineOrganize.plan(duplicate, options: options)
        }
        #expect(throws: LogicProjectData.Failure.self) {
            try OfflineOrganize.plan(data, options: .init(overrides: [.init(channel: "Audio 9", group: .bass, name: nil, color: nil)]))
        }
    }

    @Test("copies in one project: numbered beside their original, the rule in the step, a doubtful one left alone")
    func copySuffixes() throws {
        let data = try LogicProjectData(bytes: Self.projectBytes(["Kick", "Kick copy", "Kick copy 2", "Hard copy", "Vox *copied"]))
        let plan = try OfflineOrganize.plan(data, options: .init(steps: [.name]))
        #expect(plan.result.map(\.name) == ["Kick", "Kick 2", "Kick 3", "Hard copy", "Vox"])
        #expect(plan.steps.map { $0.detail["rules"] } == Array(repeating: .array([.string("copy_suffix")]), count: 3))
        guard case .array(let left)? = plan.json["left_alone"] else { Issue.record("no left_alone"); return }
        #expect(left.contains { $0.objectValue?["name"] == .string("Hard copy") && $0.objectValue?["reason"]?.stringValue?.contains("Hard") == true })
        #expect(plan.json["unclassified_ratio"] == .double(0.2))
        #expect(try OfflineOrganize.plan(data, options: .init(overrides: [.init(channel: "Audio 4", group: nil, name: "Hard", color: nil)], steps: [.name]))
            .result.map(\.name)[3] == "Hard")
    }

    @Test("A drum send prevents reuse of the vocals' output Aux when no other bus is free")
    func sharedAuxSend() throws {
        var data = try LogicProjectData(bytes: Self.projectBytes(["Lead Vox", "Vox 2", "Drums"], aux: true))
        let stub = try #require(data.records.first { $0.tag == "OCuA" && $0.owner == 700 })
        let bare = Array(data.bytes[stub.payload..<(stub.payload + 153)]) + Array(data.bytes[(stub.end - 48)..<stub.end])
        data = try data.replacingPayload(of: stub, with: bare)
        try data.prepareReturn(for: "Bus 1")
        let members = ["Audio 1", "Audio 2"]
        for member in members { try data.setOutput(member, to: "Bus 1") }
        try data.addSend("Audio 3", bus: 1, decibels: 0)
        let before = data.bytes
        #expect(throws: LogicProjectData.Failure.self) {
            try data.createTrackStack(name: "Vocals", members: members, summing: true)
        }
        #expect(data.bytes == before)
    }

    @Test("A summing stack names the existing exclusive Aux without replacing its object")
    func reusedAuxName() throws {
        var data = try LogicProjectData(bytes: Self.projectBytes(["Lead Vox", "Vox 2"], aux: true))
        let stub = try #require(data.records.first { $0.tag == "OCuA" && $0.owner == 700 })
        // A never-used return has a bare 201-byte channel with its routing UUIDs at the end.
        let bare = Array(data.bytes[stub.payload..<(stub.payload + 153)]) + Array(data.bytes[(stub.end - 48)..<stub.end])
        data = try data.replacingPayload(of: stub, with: bare)
        try data.prepareReturn(for: "Bus 1")
        let members = ["Audio 1", "Audio 2"]
        for member in members { try data.setOutput(member, to: "Bus 1") }
        let original = try data.trackObject(forChannel: "Aux 1").objectID
        try data.createTrackStack(name: "Vocals", members: members, summing: true)
        #expect(try data.trackObject(forChannel: "Aux 1").objectID == original)
        let rows = try OfflineOrganize.rows(data)
        #expect(rows.first { $0.channel == "Aux 1" }?.name == "Vocals")
        #expect(rows.filter { $0.depth == 1 }.compactMap(\.channel) == members)
    }

    @Test("summing stacks when asked for: the members feed the stack's strip, the first takes the free Aux, the next a new one")
    func summing() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let copy = dir.appendingPathComponent("S.logicx")
        let source = try Base.makeProject(in: dir, bytes: Self.projectBytes(["Kick", "Lead Vox", "Snare", "Take", "Vox 2"], aux: true))
        let folder = try await Self.call("organize_plan", ["path": .string(source.path)])
        let plan = try await Self.call("organize_plan", ["path": .string(source.path), "stack_type": .string("summing")])
        #expect(folder["digest"] as? String != plan["digest"] as? String)
        let steps = (plan["steps"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "stack" }
        let possible = try #require(steps.first?["possible"] as? Bool)
        #expect(possible)
        #expect(steps.first?["stack"] as? String == "summing")
        #expect((steps.first?["members_output_before"] as? [String: String]) == ["Audio 2": "Output 1-2", "Audio 5": "Output 1-2"])
        // The synthetic project has one bus, so the second group has none left and says so.
        #expect(steps.count == 2)
        let lastReason = try #require(steps.last?["reason"] as? String)
        #expect(lastReason.contains("bus"))
        let done = try await Self.call("offline_edit", try Self.applying(plan, to: copy))
        #expect(done["state"] as? String == "A", "\(done["hint"] ?? "")")
        let data = try OfflineProjectEditor.load(copy), rows = try OfflineOrganize.rows(data)
        #expect(rows.first { $0.channel == "Aux 1" }?.name == "Vocals")
        #expect(rows.filter { $0.depth == 1 }.map(\.name) == ["Lead Vox", "Vox 2"])
        func route(_ c: String) throws -> [String] { let r = data.routing(of: try data.routedChannel(c)); return [r.output, r.input] }
        #expect(try route("Audio 2")[0] == "Bus 1" && route("Audio 5")[0] == "Bus 1")
        #expect(try route("Aux 1") == ["Output 1-2", "Bus 1"])
        // Logic gives the bus an id of its own when it is first used.
        let bus = try #require(data.routedChannels().first { $0.label == "Bus 1" })
        #expect(bus.own != Self.unusedBus && bus.own.contains { $0 != 0 })
        #expect(try data.routedChannel("Audio 2").destination == bus.own && data.routedChannel("Aux 1").input == bus.own)
        #expect(try route("Audio 1")[0] == "Output 1-2" && route("Audio 4")[0] == "Output 1-2")
        #expect(LogicProjectData.trackStacks(data.arrangeRows(try data.arrangeRun())).map(\.summing) == [true])
        #expect(try await Self.call("organize_plan", ["path": .string(source.path), "stack_type": .string("vca")])["error"] as? String == "invalid_params")
    }

    @Test("the Library patch of a strip decides over a name that says nothing or lies, in English and Korean", arguments: [
        ["Audio 1", "Vocal", "Bass", "Guitar", "Untitled"], ["오디오 1", "보컬", "베이스", "일렉기타", "무제"],
    ])
    func patchOverName(names: [String]) throws {
        let bytes = Self.projectBytes(names, patches: [
            1: ("Bass", "Fingerstyle.cst"), 2: ("01 Kicks", "Deep Kick.cst"), 3: ("Bass", "Picked"), 4: ("Mellotron", "M400"), 5: ("User Patches", "My Piano"),
        ])
        let data = try LogicProjectData(bytes: bytes)
        #expect(data.stripPatches()[2] == .init(name: "Deep Kick", folder: "01 Kicks"))
        let plan = try OfflineOrganize.plan(data, options: .init())
        guard case .array(let tracks)? = plan.json["tracks"] else { Issue.record("no tracks"); return }
        let rows = tracks.compactMap(\.objectValue)
        #expect(rows.map { $0["group"]?.stringValue } == ["bass", "drums", "bass", "other", "keys"])
        #expect(rows.map { $0["signal"]?.stringValue } == ["patch", "patch", "patch", "none", "patch_name"])
        // Kicks against "Vocal": both are named, the patch decides. A folder of several kinds against a name: neither is sure.
        #expect(rows.map { $0["disagree"]?.boolValue } == [false, true, false, true, false])
        guard case .array(let said)? = rows[1]["evidence"] else { Issue.record("no evidence"); return }
        #expect(said.map { $0.objectValue?["signal"]?.stringValue } == ["patch", "name_keyword"])
        guard case .array(let left)? = plan.json["left_alone"] else { Issue.record("no left_alone"); return }
        let reasons = left.compactMap { $0.objectValue?["reason"]?.stringValue }
        #expect(reasons.contains { $0.contains("M400") && $0.contains(names[3]) && $0.contains("disagree") })
        // The caller outranks them all.
        let mine = try OfflineOrganize.plan(data, options: .init(overrides: [.init(channel: "Audio 2", group: .fx, name: nil, color: nil)]))
        guard case .array(let again)? = mine.json["tracks"] else { Issue.record("no tracks"); return }
        #expect(again[1].objectValue?["group"] == .string("fx") && again[1].objectValue?["signal"] == .string("override"))
    }

    @Test("a Session Player region is known by its own record and names its kind")
    func sessionPlayer() throws {
        func record(_ type: String, owner: Int, ownerType: Int = 0x17) -> [UInt8] {
            let json = Array(#"{"RegionType":"\#(type)","rComp":0.5}"#.utf8)
            var p = [UInt8](repeating: 0, count: 36) + json
            LogicProjectData.put32(&p, 8, ownerType); LogicProjectData.put32(&p, 12, owner)
            LogicProjectData.put32(&p, 24, 5); LogicProjectData.put32(&p, 28, json.count)
            let rec = Create.rec
            return rec("MneG", 0, 0xFFFF, 1, 4, p)
        }
        var bytes = Self.projectBytes(["Audio 1"])
        bytes += record("Type_AcousticDrummerV2", owner: 32) + record("Type_ElectricBassV2", owner: 40) + record("Type_AcousticPianoV2", owner: 7, ownerType: 0x14)
        LogicProjectData.put32(&bytes, 0x10, bytes.count - 24)
        #expect(try LogicProjectData(bytes: bytes).sessionPlayerTypes() == [32: "Type_AcousticDrummerV2", 40: "Type_ElectricBassV2"])
        let types = ["Type_ElectronicDrummerV2", "Type_PercussionV2", "Type_SynthSubBass", "Type_AcousticPianoV2", "Type_PadPlayerV2", "Type_DemoCharacter"]
        #expect(types.map { OfflineOrganize.group(ofPlayer: $0) } == [.drums, .drums, .bass, .keys, .synths, nil])
        let drums = OfflineOrganize.evidence(name: "Vocal", type: .softwareInstrument, patch: nil, players: ["Type_AcousticDrummerV2"], instrument: nil)
        #expect(OfflineOrganize.decide(drums)?.signal == "session_player_region" && drums.map(\.group) == [.drums, .vocals])
        let both = OfflineOrganize.evidence(name: "Inst 3", type: .softwareInstrument, patch: .init(name: "Felt", folder: "Acoustic Piano"),
                                            players: ["Type_ElectricBassV2"], instrument: "Drum Kit Designer")
        #expect(OfflineOrganize.decide(both) == nil && both.map(\.signal) == ["patch", "session_player_region", "instrument"])
    }

    @Test("malformed options are refused", arguments: [
        ["steps": .array([.string("sort")])], ["steps": .array([])], ["order": .string("Audio 1")],
        ["order": .array([.string("A"), .string("A")])], ["order": .array([.string("A")]), "steps": .array([.string("name")])],
        ["overrides": .array([.object(["channel": .string("Audio 1")])])],
        ["overrides": .array([.object(["channel": .string("Audio 1"), "color": .string("brown")])])],
        ["overrides": .array([.object(["channel": .string("Audio 1"), "color": .int(256)])])],
        ["overrides": .array([.object(["channel": .string("Audio 1"), "group": .string("choir")])])],
    ] as [[String: Value]])
    func malformed(params: [String: Value]) {
        #expect(throws: LogicProjectData.Failure.self) { try OfflineOrganize.parseOptions(params) }
    }

    @Test("a session repair and an organize plan go into one copy; two names for one track are refused")
    func withSessionRepair() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let source = try Base.makeProject(in: dir, bytes: Self.projectBytes(["Take", "Bass", "Vox.wav"]))
        let copy = dir.appendingPathComponent("R.logicx")
        let plan = try await Self.call("organize_plan", ["path": .string(source.path)])
        var params = try Self.applying(plan, to: copy)
        params["mode"] = .string("session_repair")
        func repair(_ strip: String, _ name: String) throws -> Value {
            .object(try Issue1906OfflineProjectTests.plan(steps: [Issue1906OfflineProjectTests.nameStep("trk_a", strip: strip, to: name)]))
        }
        params["repair_plan"] = try repair("Audio 3", "Other")
        let conflict = try await Self.call("offline_edit", params)
        #expect(conflict["error"] as? String == "invalid_params" && !FileManager.default.fileExists(atPath: copy.path))
        params["repair_plan"] = try repair("Audio 1", "Room")
        let done = try await Self.call("offline_edit", params)
        #expect(done["state"] as? String == "A", "\(done["hint"] ?? "")")
        #expect(try OfflineOrganize.rows(OfflineProjectEditor.load(copy)).map(\.name) == ["Room", "Vox", "Bass"])
    }

    @Test("a repair step finds its channel by the track name the live Mixer showed; a name two tracks share is refused")
    func repairByTrackName() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let source = try Base.makeProject(in: dir, bytes: Self.projectBytes(["Drums", "Lead", "Take", "Take"]))
        func edit(_ strip: String, _ n: Int) async throws -> [String: Any] {
            let plan = try Issue1906OfflineProjectTests.plan(steps: [Issue1906OfflineProjectTests.nameStep("trk_a", strip: strip, to: "Lead Vox")])
            return try await Self.call("offline_edit", ["mode": .string("session_repair"), "source": .string(source.path), "confirmed": .bool(true),
                "destination": .string(dir.appendingPathComponent("N\(n).logicx").path), "repair_plan": .object(plan)])
        }
        let done = try await edit("Lead", 1)
        #expect(done["state"] as? String == "A", "\(done["hint"] ?? "")")
        #expect(try OfflineOrganize.rows(OfflineProjectEditor.load(dir.appendingPathComponent("N1.logicx"))).map(\.name) == ["Drums", "Lead Vox", "Take", "Take"])
        // Without an associated strip the track's own name is enough; a label is no name.
        func unassociated(_ track: String, _ n: Int) async throws -> [String: Any] {
            guard case .object(var step) = Issue1906OfflineProjectTests.nameStep("trk_a", strip: track, to: "Room") else { return [:] }
            step["associated_strip_names"] = .null
            return try await Self.call("offline_edit", ["mode": .string("session_repair"), "source": .string(source.path), "confirmed": .bool(true),
                "destination": .string(dir.appendingPathComponent("N\(n).logicx").path),
                "repair_plan": .object(try Issue1906OfflineProjectTests.plan(steps: [.object(step)]))])
        }
        #expect(try await unassociated("Drums", 3)["state"] as? String == "A")
        for (n, name) in ["Take", "Audio 1"].enumerated() {
            #expect(try await unassociated(name, 4 + n)["error"] as? String == "invalid_params")
        }
        let shared = try await edit("Take", 2)
        #expect(shared["error"] as? String == "invalid_params" && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("N2.logicx").path))
    }

    @Test("a new instrument that renumbers a later channel is not refused as a change to that channel")
    func instrumentBeforeANumberGap() async throws {
        var bytes = Create.addProjectBytes()
        let old = Array(" Inst 1".utf8), new = Array(" Inst 9".utf8)
        for i in 0..<(bytes.count - old.count) where Array(bytes[i..<(i + old.count)]) == old { bytes.replaceSubrange(i..<(i + old.count), with: new) }
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let source = try Base.makeProject(in: dir, bytes: bytes)
        let done = try await Self.call("offline_edit", ["source": .string(source.path), "destination": .string(dir.appendingPathComponent("I.logicx").path),
            "confirmed": .bool(true), "edits": .array([.object(["field": .string("track_create"), "value": .string("instrument"),
                                                               "after": .string("Audio 1"), "name": .string("New")])])])
        #expect(done["state"] as? String == "A", "\(done["hint"] ?? "")")
    }

    @Test("organize_plan with a path refuses a missing file, a snapshot beside it and unknown parameters")
    func planRefusals() async throws {
        #expect(try await Self.call("organize_plan", ["path": .string("/nowhere/x.logicx")])["error"] as? String == "element_not_found")
        for extra in ["snapshot_id", "other"] {
            #expect(try await Self.call("organize_plan", ["path": .string("/x.logicx"), extra: .string("s")])["error"] as? String == "invalid_params")
        }
    }

    @Test("a Logic 13 save filled up to 30 and 60 tracks is organized without a refused step", .enabled(if: Edit.fixture != nil), arguments: [30, 60])
    func realSession(count: Int) throws {
        let path = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["LPM_LOGIC13_FIXTURE"])).appendingPathComponent("T1.logicx")
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        var data = try OfflineProjectEditor.load(path)
        let have = try OfflineOrganize.rows(data).count, names = Self.session(count)
        let creates = (0..<(count - have)).map {
            OfflineProjectEditor.Operation.trackCreate(kind: $0 % 3 == 0 ? "instrument" : "audio", after: "Audio 3", name: names[$0])
        }
        // The click's channel is Inst 256 here: each new instrument moves it to the next number.
        let made = try OfflineProjectEditor.requested(creates, from: data), empty = OfflineProjectEditor.state(data)
        for op in creates { try op.apply(to: &data) }
        let full = OfflineProjectEditor.state(data)
        #expect(Set(empty.keys).union(full.keys).filter { empty[$0] != full[$0] && !made.touched.contains($0) }.isEmpty)
        for summing in [false, true] {
            let clock = ContinuousClock(), start = clock.now
            let plan = try OfflineOrganize.plan(data, options: .init(summing: summing)), planned = clock.now
            let refused = plan.steps.filter { $0.reason != nil }
            #expect(refused.isEmpty, "\(refused.map { "\($0.id): \($0.reason!)" })")
            let want = try OfflineProjectEditor.requested(plan.operations, from: data)
            var edited = data
            for op in plan.operations { try op.apply(to: &edited) }
            #expect(OfflineProjectEditor.observe(want.values.keys, in: edited) == want.values)
            let after = OfflineProjectEditor.state(edited)
            #expect(Set(full.keys).union(after.keys).filter { full[$0] != after[$0] && !want.touched.contains($0) }.isEmpty)
            #expect(try OfflineOrganize.plan(edited, options: .init(summing: summing)).steps.isEmpty)
            let stacks = LogicProjectData.trackStacks(edited.arrangeRows(try edited.arrangeRun()))
            // A folder for every group of at least two tracks, as many as the plan names.
            let folders = plan.steps.filter { $0.kind == .stack }.count
            #expect(stacks.count == folders && folders >= 5 && stacks.allSatisfy { $0.summing == summing })
            print("SESSION \(count) summing \(summing): \(stacks.count) folders, \(have) tracks before, \(plan.steps.count) steps, plan \(planned - start), check \(clock.now - planned)")
        }
    }

    @Test("on Logic 13 saves, the plan applies in memory, reads back and changes nothing else", .enabled(if: Edit.fixture != nil))
    func realSaves() throws {
        try Edit.eachFixture {
            let path = try #require(Edit.fixture), original = try OfflineProjectEditor.load(URL(fileURLWithPath: path))
            let clock = ContinuousClock(), start = clock.now
            let plan = try OfflineOrganize.plan(original, options: .init())
            let planned = clock.now
            var edited = original
            for op in plan.operations { try op.apply(to: &edited) }
            #expect(try OfflineOrganize.rows(edited) == plan.result)
            let want = try OfflineProjectEditor.requested(plan.operations, from: original)
            let got = OfflineProjectEditor.observe(want.values.keys, in: edited)
            #expect(got == want.values)
            let before = OfflineProjectEditor.state(original), after = OfflineProjectEditor.state(edited)
            #expect(Set(before.keys).union(after.keys).filter { before[$0] != after[$0] && !want.touched.contains($0) }.isEmpty)
            let name = (path as NSString).lastPathComponent
            print("ORGANIZE \(name): \(plan.steps.count) steps, plan \(planned - start), check \(clock.now - planned)")
            for s in plan.steps where s.reason != nil { print("  \(name) \(s.id): \(s.reason ?? "")") }
            print("  \(name) \(plan.result.map { "\(String(repeating: "  ", count: $0.depth))\($0.name)[\($0.channel ?? "-") \($0.color ?? -1)]" }.joined(separator: " | "))")
        }
    }
}
