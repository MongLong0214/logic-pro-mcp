import AppKit
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1906 phase 3: offline save_as / new / session repair, the Logic version gate, disk preset
/// and library scans, and the live gate's offline_read comparison. Synthetic projects only.
@Suite("Issue1906 offline project modes")
struct Issue1906OfflineProjectTests {
    typealias Base = Issue1906OfflineEditorTests

    static func json(_ result: CallTool.Result) throws -> [String: Any] {
        guard case .text(let text, _, _) = result.content.first,
              let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        return object
    }

    /// The synthetic project with every "Inst 1" channel relabelled (a Korean Logic's label).
    static func relabelled(_ label: String) -> [UInt8] {
        var bytes = Base.projectBytes()
        let old = Array(" Inst 1".utf8), new = Array(" \(label)".utf8)
        var i = 0
        while i + old.count <= bytes.count {
            if Array(bytes[i..<i + old.count]) == old {
                bytes.replaceSubrange(i..<i + old.count, with: [UInt8](repeating: 0, count: old.count))
                bytes.replaceSubrange(i..<i + new.count, with: new)
                i += new.count
            } else { i += 1 }
        }
        return bytes
    }

    // MARK: - Version gate

    @Test("the gate admits Logic 13 saves and names a 12.3.1 or newer format instead of guessing")
    func versionGate() throws {
        #expect(OfflineVersionGate.check(fileFormat: 2514, installed: "13.0", checkInstalled: true).allowed)
        #expect(OfflineVersionGate.check(fileFormat: 2514, installed: "13.1.2", checkInstalled: true).allowed)
        #expect(OfflineVersionGate.check(fileFormat: 2514, installed: nil, checkInstalled: false).allowed)
        let old = OfflineVersionGate.check(fileFormat: 2513, installed: "13.0", checkInstalled: true)
        #expect(!old.allowed && old.fileLogicVersion == "12.3.1")
        let oldReason = try #require(old.reason)
        #expect(oldReason.contains("12.3.1") && oldReason.contains("Logic 13"))
        let newer = OfflineVersionGate.check(fileFormat: 2600, installed: "13.0", checkInstalled: true)
        let newerReason = try #require(newer.reason)
        #expect(!newer.allowed && newerReason.contains("newer"))
        let installed12 = OfflineVersionGate.check(fileFormat: 2514, installed: "12.3.1", checkInstalled: true)
        let installedReason = try #require(installed12.reason)
        #expect(!installed12.allowed && installedReason.contains("12.3.1"))
        // Logic not installed: an edit cannot be proven by a re-save.
        #expect(!OfflineVersionGate.check(fileFormat: 2514, installed: nil, checkInstalled: true).allowed)
        #expect(OfflineVersionGate.check(fileFormat: 2513, installed: nil, checkInstalled: false).json["file_logic_version"] as? String == "12.3.1")
    }

    @Test("the installed version is read from the bundle's Info.plist without launching it")
    func installedVersion() throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let app = dir.appendingPathComponent("Logic Pro.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try (["CFBundleShortVersionString": "13.0"] as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
        #expect(OfflineVersionGate.installedLogicVersion(appPath: app.path) == "13.0")
        #expect(OfflineVersionGate.installedLogicVersion(appPath: dir.appendingPathComponent("None.app").path) == nil)
    }

    @Test("a 12.3.1 project is refused before any copy, open or write")
    func gateRefusesOldFormat() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Base.projectBytes(format: 2513))
        let dst = dir.appendingPathComponent("Copy.logicx")
        let logic = Base.FakeLogic()
        let out = await OfflineProjectEditor.runGated(.init(source: src.path, destination: dst.path, owned: false, operations: []),
                                                      session: logic.session())
        #expect(!out.success)
        #expect(out.json["state"] as? String == "C" && out.json["error"] as? String == "unsupported_state")
        let wrote = try #require(out.json["write_attempted"] as? Bool)
        #expect(!wrote)
        #expect((out.json["version_gate"] as? [String: Any])?["file_logic_version"] as? String == "12.3.1")
        #expect(!FileManager.default.fileExists(atPath: dst.path) && logic.log.isEmpty)
    }

    @Test("an installed Logic other than 13 refuses an edit")
    func gateRefusesInstalledLogic12() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        let logic = Base.FakeLogic()
        var session = logic.session()
        session.logicVersion = { "12.3.1" }
        let out = await OfflineProjectEditor.runGated(.init(source: src.path, destination: dir.appendingPathComponent("E.logicx").path,
                                                            owned: false, operations: [.pan(channel: "Inst 1", value: 5)]),
                                                      session: session)
        #expect(!out.success && out.json["error"] as? String == "unsupported_state" && logic.log.isEmpty)
        session.logicVersion = { "13.0" }
        let ok = await OfflineProjectEditor.runGated(.init(source: src.path, destination: dir.appendingPathComponent("F.logicx").path,
                                                           owned: false, operations: [.pan(channel: "Inst 1", value: 5)]),
                                                     session: session)
        #expect(ok.success, "\(ok.json)")
    }

    @Test("offline_read reports the file's Logic version with Logic not running")
    func readReportsVersion() throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        let out = OfflineProjectEditor.readWithVersion(path: src.path)
        #expect(out.success)
        let gate = try #require(out.json["version_gate"] as? [String: Any])
        let allowed = try #require(gate["allowed"] as? Bool)
        #expect(gate["file_logic_version"] as? String == "13.0" && allowed)
        #expect(gate["installed_logic_version"] == nil)
    }

    // MARK: - save_as and new

    private func params(_ p: [String: String]) -> [String: Value] { p.mapValues { .string($0) } }

    @Test("save_as copies a closed project and is proven by two Logic round trips")
    func saveAs() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        let dst = dir.appendingPathComponent("Saved As.logicx")
        let logic = Base.FakeLogic()   // Logic not running: no open documents
        let request = try OfflineProjectEditor.parseProjectMode(.saveAs, params: params(["source": src.path, "destination": dst.path]))
        #expect(request.operations.isEmpty && !request.owned)
        var session = logic.session()
        session.watchOpen = { { 7 } }
        let out = await OfflineProjectEditor.runGated(request, session: session)
        #expect(out.json["front_taken_ms"] as? Int == 14)
        let rounds = try #require(out.json["rounds"] as? [[String: Any]])
        #expect(rounds.compactMap { $0["front_taken_ms"] as? Int } == [7, 7])
        #expect(out.success, "\(out.json)")
        let verified = try #require(out.json["verified"] as? Bool)
        #expect(out.json["state"] as? String == "A" && verified)
        #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
        #expect(try OfflineProjectEditor.load(dst).bytes == Base.projectBytes())
        #expect(try OfflineProjectEditor.load(src).bytes == Base.projectBytes())
    }

    @Test("save_as refuses while Logic holds documents, in any number of windows")
    func saveAsWithOpenDocuments() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        let logic = Base.FakeLogic()
        logic.open = ["/Users/x/A.logicx", "/Users/x/B.logicx"]
        let request = try OfflineProjectEditor.parseProjectMode(
            .saveAs, params: params(["source": src.path, "destination": dir.appendingPathComponent("C.logicx").path]))
        let out = await OfflineProjectEditor.runGated(request, session: logic.session())
        let wrote = try #require(out.json["write_attempted"] as? Bool)
        #expect(!out.success && out.json["open_document_count"] as? Int == 2 && !wrote)
    }

    @Test("unreadable open documents (a second Logic instance) refuse before any write")
    func secondInstance() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        var session = Base.FakeLogic().session()
        session.openDocuments = { nil }
        let request = try OfflineProjectEditor.parseProjectMode(
            .saveAs, params: params(["source": src.path, "destination": dir.appendingPathComponent("C.logicx").path]))
        let out = await OfflineProjectEditor.runGated(request, session: session)
        #expect(!out.success && out.json["error"] as? String == "readback_unavailable")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("C.logicx").path))
    }

    @Test("an untitled project has no file to copy: save_as refuses it honestly")
    func saveAsUntitled() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let request = try OfflineProjectEditor.parseProjectMode(
            .saveAs, params: params(["source": dir.appendingPathComponent("Untitled.logicx").path,
                                     "destination": dir.appendingPathComponent("C.logicx").path]))
        let out = await OfflineProjectEditor.runGated(request, session: Base.FakeLogic().session())
        let wrote = try #require(out.json["write_attempted"] as? Bool)
        #expect(!out.success && out.json["error"] as? String == "element_not_found" && !wrote)
    }

    @Test("a copy Logic's save changes is a readback mismatch, not a success")
    func saveAsMismatch() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        let logic = Base.FakeLogic()
        logic.resave = { bytes in var d = try! LogicProjectData(bytes: bytes); try! d.setPan("Inst 1", 30); return d.bytes }
        let request = try OfflineProjectEditor.parseProjectMode(
            .saveAs, params: params(["source": src.path, "destination": dir.appendingPathComponent("C.logicx").path]))
        let out = await OfflineProjectEditor.runGated(request, session: logic.session())
        #expect(!out.success && out.json["error"] as? String == "readback_mismatch" && out.json["state"] as? String == "C")
    }

    @Test func missingKeyboardOwnerDoesNotAbortVerification() async throws {
        let watch = OfflineProjectEditor.Session.OpenWatch(logic: .current, keyboardOwner: { nil })
        #expect(watch == nil)
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        let dst = dir.appendingPathComponent("Unwatched.logicx")
        let request = try OfflineProjectEditor.parseProjectMode(.saveAs, params: params(["source": src.path, "destination": dst.path]))
        let logic = Base.FakeLogic()
        var session = logic.session()
        session.watchOpen = { { watch?.finish() } }
        let out = await OfflineProjectEditor.runGated(request, session: session)
        #expect(out.success)
        #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
        #expect(out.json["front_taken_ms"] is NSNull)
        #expect(out.json["front_watch"] as? String == "unavailable")
    }

    @Test func backgroundConfigurationAndFocusRecovery() {
        for hidden in [true, false] {
            let config = OfflineProjectEditor.Session.openConfiguration(hidden: hidden)
            #expect(!config.activates)
            if hidden { #expect(config.hides) } else { #expect(!config.hides) }
        }
        var focus = OfflineProjectEditor.Session.OpenFocus(logic: 10, prior: 20)
        let initial = focus.observe(20, now: 0)
        #expect(!initial)
        let restore = focus.observe(10, now: 1)
        #expect(restore)
        let pending = focus.observe(10, now: 2)
        #expect(!pending)
        let returned = focus.observe(20, now: 8)
        #expect(!returned)
        #expect(focus.milliseconds == 7)
        let other = focus.observe(30, now: 9)
        #expect(!other)
        let afterSwitch = focus.observe(10, now: 10)
        #expect(!afterSwitch)
        let leftLogic = focus.observe(30, now: 13)
        #expect(!leftLogic)
        #expect(focus.milliseconds == 10)
    }

    @Test("the verification open leaves the typing application in front")
    func backgroundOpen() {
        let args = OfflineProjectEditor.Session.verificationArguments("/tmp/A B.logicx", edition: "com.apple.logic10")
        #expect(args == ["-g", "-b", "com.apple.logic10", "/tmp/A B.logicx"])
    }

    @Test("new copies a template by absolute path or by name from the templates folder")
    func newFromTemplate() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let templates = dir.appendingPathComponent("Project Templates")
        try FileManager.default.createDirectory(at: templates, withIntermediateDirectories: true)
        _ = try Base.makeProject(in: templates, name: "Band")
        let byName = try OfflineProjectEditor.parseProjectMode(
            .new, params: params(["source": "Band", "destination": dir.appendingPathComponent("Song.logicx").path]),
            templateFolder: templates)
        #expect(byName.source == templates.appendingPathComponent("Band.logicx").path)
        let out = await OfflineProjectEditor.runGated(byName, session: Base.FakeLogic().session())
        #expect(out.success, "\(out.json)")
        let byPath = try OfflineProjectEditor.parseProjectMode(
            .new, params: params(["source": templates.appendingPathComponent("Band.logicx").path,
                                  "destination": dir.appendingPathComponent("Song 2.logicx").path]), templateFolder: templates)
        #expect(byPath.source.hasSuffix("Band.logicx"))
        let missing = try OfflineProjectEditor.parseProjectMode(
            .new, params: params(["source": "Nope", "destination": dir.appendingPathComponent("Song 3.logicx").path]),
            templateFolder: templates)
        let refused = await OfflineProjectEditor.runGated(missing, session: Base.FakeLogic().session())
        #expect(!refused.success && refused.json["error"] as? String == "element_not_found")
    }

    @Test("mode parameters are checked before anything runs")
    func modeParams() throws {
        #expect(throws: (any Error).self) { try OfflineProjectEditor.projectMode(["mode": .string("rename")]) }
        #expect(try OfflineProjectEditor.projectMode([:]) == .edit)
        #expect(throws: (any Error).self) {   // no destination
            try OfflineProjectEditor.parseProjectMode(.saveAs, params: ["source": .string("/a.logicx")])
        }
        #expect(throws: (any Error).self) {   // owned is not a mode of these
            try OfflineProjectEditor.parseProjectMode(.saveAs, params: ["source": .string("/a.logicx"), "destination": .string("/b.logicx"),
                                                                         "owned": .bool(true)])
        }
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parseProjectMode(.new, params: ["source": .string("../x"), "destination": .string("/b.logicx")])
        }
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parseProjectMode(.new, params: ["source": .string("T"), "repair_plan": .object([:]),
                                                                      "destination": .string("/b.logicx")])
        }
    }

    @Test("a Korean Logic's channel labels survive save_as unchanged")
    func koreanLabels() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let bytes = Self.relabelled("악기 1")
        let src = try Base.makeProject(in: dir, bytes: bytes)
        #expect(try OfflineProjectEditor.load(src).channels().map(\.label).contains("악기 1"))
        let request = try OfflineProjectEditor.parseProjectMode(
            .saveAs, params: params(["source": src.path, "destination": dir.appendingPathComponent("복사본.logicx").path]))
        let out = await OfflineProjectEditor.runGated(request, session: Base.FakeLogic().session())
        #expect(out.success, "\(out.json)")
        #expect(try OfflineProjectEditor.load(dir.appendingPathComponent("복사본.logicx")).bytes == bytes)
    }

    @Test("the dispatcher runs save_as through offline_edit and labels the mode")
    func dispatcherSaveAs() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir)
        let out = await ProjectDispatcher.handle(
            command: "offline_edit",
            params: ["mode": .string("save_as"), "source": .string(src.path),
                     "destination": .string(dir.appendingPathComponent("D.logicx").path), "confirmed": .bool(true)],
            router: ChannelRouter(), cache: StateCache(), offlineSession: Base.FakeLogic().session())
        #expect(!(try #require(out.isError as Bool?)))
        let body = try Self.json(out)
        #expect(body["mode"] as? String == "save_as" && body["state"] as? String == "A")
        let bad = await ProjectDispatcher.handle(
            command: "offline_edit",
            params: ["mode": .string("save_as"), "source": .string(src.path), "confirmed": .bool(true)],
            router: ChannelRouter(), cache: StateCache(), offlineSession: Base.FakeLogic().session())
        let badWrote = try #require(try Self.json(bad)["write_attempted"] as? Bool)
        #expect(!badWrote)
    }

    // MARK: - Session repair

    static func plan(steps: [Value], questions: [Value] = []) throws -> [String: Value] {
        var plan: [String: Value] = [
            "schema": .string(ProjectSessionAudit.sessionRepairPlanSchema), "read_only": .bool(true),
            "steps": .array(steps), "preview": .array(steps), "questions": .array(questions),
        ]
        plan["digest"] = .string(try OfflineSessionRepair.digest(of: plan))
        plan["plan_id"] = .string("plan_test")
        return plan
    }

    static func nameStep(_ ref: String, strip: String, to name: String, blocked: [String] = ["naming_operation_unregistered"]) -> Value {
        .object(["id": .string("name_\(ref)"), "kind": .string("name"), "target_ref": .string(ref),
                 "before": .object(["name": .string(strip)]), "after": .object(["name": .string(name)]),
                 "associated_strip_names": .array([.object(["target_ref": .string("mix_1"), "observed_name": .string(strip)])]),
                 "blocked_reasons": .array(blocked.map(Value.string))])
    }

    @Test("a repair plan becomes offline edits on the strips the plan observed, Korean labels included")
    func repairEdits() throws {
        let input: Value = .object(["id": .string("input_t"), "kind": .string("input_assignment"), "target_ref": .string("trk_a"),
                                    "after": .object(["kind": .string("bus"), "number": .int(3)]),
                                    "blocked_reasons": .array([.string("input_goal_verification_unavailable")])])
        let send: Value = .object(["id": .string("send_t"), "kind": .string("send_assignment"), "target_ref": .string("trk_a"),
                                   "physical_slot": .int(1), "before": .object(["bus": .int(2)]),
                                   "after": .object(["target": .string("t"), "bus": .int(4)]),
                                   "blocked_reasons": .array([.string("exact_target_send_adapter_unavailable")])])
        let edits = try OfflineSessionRepair.edits(plan: try Self.plan(steps: [Self.nameStep("trk_a", strip: "악기 1", to: "Lead"), input, send]))
        #expect(edits.count == 3)
        #expect(edits[0]["field"] as? String == "track_name" && edits[0]["channel"] as? String == "악기 1" && edits[0]["value"] as? String == "Lead")
        #expect(edits[1]["field"] as? String == "input" && edits[1]["value"] as? String == "Bus 3")
        #expect(edits[2]["field"] as? String == "send_destination" && edits[2]["slot"] as? Int == 1 && edits[2]["value"] as? Int == 4)
    }

    @Test("a plan that is altered, open, or holds a step the file cannot express is refused whole")
    func repairRefusals() throws {
        var tampered = try Self.plan(steps: [Self.nameStep("trk_a", strip: "Inst 1", to: "Lead")])
        tampered["steps"] = .array([Self.nameStep("trk_a", strip: "Inst 1", to: "Other")])
        #expect(throws: (any Error).self) { try OfflineSessionRepair.edits(plan: tampered) }
        #expect(throws: (any Error).self) {
            try OfflineSessionRepair.edits(plan: try Self.plan(steps: [Self.nameStep("trk_a", strip: "Inst 1", to: "Lead")],
                                                                 questions: [.string("which bus?")]))
        }
        let visibility: Value = .object(["id": .string("mixer_visibility"), "kind": .string("mixer_visibility"),
                                         "after": .object(["visible": .bool(true)]), "blocked_reasons": .array([])])
        #expect(throws: (any Error).self) {
            try OfflineSessionRepair.edits(plan: try Self.plan(steps: [Self.nameStep("trk_a", strip: "Inst 1", to: "Lead"), visibility]))
        }
        // A reason about the project itself, not about a missing click adapter, still blocks.
        #expect(throws: (any Error).self) {
            try OfflineSessionRepair.edits(plan: try Self.plan(steps: [Self.nameStep("trk_a", strip: "Inst 1", to: "Lead",
                                                                                       blocked: ["bus_receiver_unverified"])]))
        }
        let unresolved: Value = .object(["id": .string("input_t"), "kind": .string("input_assignment"), "target_ref": .string("trk_z"),
                                         "after": .object(["kind": .string("bus"), "number": .int(3)]), "blocked_reasons": .array([])])
        #expect(throws: (any Error).self) { try OfflineSessionRepair.edits(plan: try Self.plan(steps: [unresolved])) }
        #expect(throws: (any Error).self) { try OfflineSessionRepair.edits(plan: try Self.plan(steps: [])) }
        var wrongSchema = try Self.plan(steps: [Self.nameStep("trk_a", strip: "Inst 1", to: "Lead")])
        wrongSchema["schema"] = .string("other")
        #expect(throws: (any Error).self) { try OfflineSessionRepair.edits(plan: wrongSchema) }
    }

    @Test("session_repair mode needs source, destination and the plan object")
    func repairModeParams() throws {
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parseProjectMode(.sessionRepair, params: ["source": .string("/a.logicx"), "destination": .string("/b.logicx")])
        }
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parseProjectMode(.sessionRepair, params: ["source": .string("/a.logicx"), "destination": .string("/b.logicx"),
                                                                                "repair_plan": .string("plan_1")])
        }
    }

    // MARK: - Disk preset and library scans

    static func presetRoots(_ dir: URL) throws -> OfflinePresetScan.Roots {
        let fm = FileManager.default
        let factory = dir.appendingPathComponent("Factory"), user = dir.appendingPathComponent("User")
        try fm.createDirectory(at: factory.appendingPathComponent("Channel EQ/01 Vocals"), withIntermediateDirectories: true)
        try Data().write(to: factory.appendingPathComponent("Channel EQ/01 Vocals/Bright Vocal.pst"))
        try Data().write(to: factory.appendingPathComponent("Channel EQ/Flat.pst"))
        try fm.createDirectory(at: user.appendingPathComponent("Channel EQ"), withIntermediateDirectories: true)
        try Data().write(to: user.appendingPathComponent("Channel EQ/My EQ.pst"))
        try Data().write(to: user.appendingPathComponent("Channel EQ/notes.txt"))
        return .init(factory: [factory.path, dir.appendingPathComponent("Missing").path], user: user.path)
    }

    @Test("presets are read from the factory and user folders with their categories")
    func presetScan() throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let roots = try Self.presetRoots(dir)
        let out = OfflinePresetScan.scan(plugin: "Channel EQ", roots: roots)
        let wrote = try #require(out.json["write_attempted"] as? Bool)
        #expect(out.success && out.json["state"] as? String == "A" && !wrote)
        let factory = try #require(out.json["factory_presets"] as? [[String: Any]])
        #expect(Set(factory.compactMap { $0["name"] as? String }) == ["Bright Vocal", "Flat"])
        #expect(factory.first { $0["name"] as? String == "Bright Vocal" }?["category"] as? String == "01 Vocals")
        #expect((out.json["user_presets"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["My EQ"])
    }

    @Test("a localized plug-in name finds no folder and lists the ones there are")
    func presetScanLocalizedName() throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let roots = try Self.presetRoots(dir)
        let out = OfflinePresetScan.scan(plugin: "채널 EQ", roots: roots)
        #expect(!out.success && out.json["error"] as? String == "element_not_found")
        #expect(out.json["available_plugins"] as? [String] == ["Channel EQ"])
        #expect(OfflinePresetScan.scan(plugin: "../etc", roots: roots).json["error"] as? String == "invalid_params")
        #expect(OfflinePresetScan.scan(plugin: "", roots: roots).json["error"] as? String == "invalid_params")
    }

    @Test("a disk preset scan refuses window-only parameters")
    func presetDispatcher() async throws {
        let out = await TrackDispatcher.handle(
            command: "scan_plugin_presets", params: ["mode": .string("disk"), "plugin": .string("Channel EQ"), "submenuOpenDelayMs": .int(100)],
            router: ChannelRouter(), cache: StateCache())
        #expect(try #require(out.isError as Bool?))
        let bad = await TrackDispatcher.handle(command: "list_library", params: ["mode": .string("panel")],
                                               router: ChannelRouter(), cache: StateCache())
        #expect(try #require(bad.isError as Bool?))
    }

    // MARK: - Live gate: offline_read against Logic's own display

    @Test("the gate's offline_read readback compares the file tempo with Logic's transport tempo")
    func gateOfflineReadComparison() {
        let response = Data(#"{"success":true,"path":"/p.logicx","file_format":2514,"editable_format":true,"write_attempted":false,"project":{"tempo":{"bpm":96,"events":1},"channels":[],"midi_regions":[]}}"#.utf8)
        let same = Data(#"{"data":{"state":{"tempo":96.0}}}"#.utf8)
        let other = Data(#"{"data":{"state":{"tempo":120.0}}}"#.utf8)
        let cached = Data(#"{"unverified":true,"data":{"state":{"tempo":96.0}}}"#.utf8)
        #expect(QualificationSemanticReadbackValidator.offlineReadTempoMatches(response, same))
        #expect(!QualificationSemanticReadbackValidator.offlineReadTempoMatches(response, other))
        #expect(!QualificationSemanticReadbackValidator.offlineReadTempoMatches(response, cached))
        let source = QualificationSemanticReadbackValidator.offlineReadTempoReadbackSource
        #expect(QualificationSemanticReadbackValidator.independentReadbackDeferral(for: "project.offline_read", readbackSource: source) == nil)
        #expect(QualificationSemanticReadbackValidator.independentReadbackDeferral(for: "project.offline_read") != nil)
        #expect(QualificationTransport.mutationRestorePolicy(for: .projectOfflineEdit) == .tempo)
    }
}
