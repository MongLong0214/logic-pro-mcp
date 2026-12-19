import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1906 phase 3: the track, plug-in and send edits not ported yet are refused (State C,
/// `not_implemented`) with nothing written and Logic never driven, whatever the project or Logic's state.
@Suite("Issue1906 offline track and routing refusals")
struct Issue1906OfflineTracksRoutingTests {
    typealias Base = Issue1906OfflineEditorTests

    static let trackFields = ["track_create", "track_duplicate", "track_delete", "track_sort", "track_stack",
                              "plugin_remove", "plugin_replace", "plugin_insert", "instrument", "midi_effect"]
    static let routingFields = ["send_add", "send_remove", "send_mode"]

    private static func edit(_ field: String, _ extra: [String: Value] = [:]) -> Value {
        var o: [String: Value] = ["field": .string(field), "channel": .string("Inst 1"), "value": .string("x")]
        for (k, v) in extra { o[k] = v }
        return .object(o)
    }

    private static func json(_ r: CallTool.Result) throws -> [String: Any] {
        guard case .text(let raw, _, _) = r.content.first else { throw NSError(domain: "wp5", code: 1) }
        return try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }

    /// Runs offline_edit through the dispatcher and checks the refusal shape and that nothing moved.
    private func expectRefused(_ edits: [Value], field: String, logic: Base.FakeLogic = .init(),
                               bytes: [UInt8] = Base.projectBytes()) async throws {
        let dir = try Base.tempDir()
        let src = try Base.makeProject(in: dir, bytes: bytes)
        let dst = dir.appendingPathComponent("E.logicx")
        let r = await ProjectDispatcher.handle(
            command: "offline_edit",
            params: ["source": .string(src.path), "destination": .string(dst.path), "confirmed": .bool(true),
                     "edits": .array(edits)],
            router: ChannelRouter(), cache: StateCache(), offlineSession: logic.session())
        #expect(try #require(r.isError as Bool?))
        let j = try Self.json(r)
        #expect(j["success"] as? Bool == false)
        #expect(j["verified"] as? Bool == false)
        #expect(j["state"] as? String == "C")
        #expect(j["error"] as? String == "not_implemented")
        #expect(j["field"] as? String == field)
        #expect(j["unconfirmed"] as? Bool == true)
        #expect(j["write_attempted"] as? Bool == false)
        #expect(!FileManager.default.fileExists(atPath: dst.path))
        #expect(try OfflineProjectEditor.load(src).bytes == bytes)
        #expect(logic.log.isEmpty)
    }

    @Test("every track, plug-in, send and I/O field is refused as unconfirmed at parse", arguments: trackFields + routingFields)
    func parseRefuses(field: String) {
        #expect(throws: LogicProjectData.Failure.self) {
            try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx",
                                            "edits": [["field": field, "channel": "Inst 1", "value": "x"]]])
        }
        guard case .unconfirmed(let f, let why)? = OfflineProjectEditor.unconfirmedField(field) else {
            Issue.record("\(field) has no refusal"); return
        }
        #expect(f == field && !why.isEmpty)
    }

    @Test("the plug-in insert and instrument refusals name the never-synthesize rule")
    func pluginRule() {
        for f in ["plugin_insert", "instrument"] {
            #expect(OfflineProjectEditor.unconfirmedField(f).map(\.description)?.contains("never synthesized") == true)
        }
        #expect(OfflineProjectEditor.unconfirmedField("fader_db") == nil)
    }

    @Test("the dispatcher answers State C not_implemented and writes nothing", arguments: trackFields + routingFields)
    func dispatcherRefuses(field: String) async throws {
        try await expectRefused([Self.edit(field)], field: field)
    }

    @Test("a supported edit beside an unconfirmed one does not go through alone")
    func mixedRequest() async throws {
        try await expectRefused([.object(["field": .string("pan"), "channel": .string("Inst 1"), "value": .int(3)]),
                                 Self.edit("track_stack", ["value": .string("Drums")])], field: "track_stack")
    }

    @Test("row edge cases: the last track, a stack holding a deleted track")
    func rowEdgeCases() async throws {
        // A project whose only track is being deleted.
        try await expectRefused([Self.edit("track_delete", ["channel": .string("Audio 2")])], field: "track_delete")
        // A delete, then a stack that names the deleted track.
        try await expectRefused([Self.edit("track_delete"), Self.edit("track_stack", ["tracks": .array([.string("Inst 1"), .string("Audio 2")])])],
                                field: "track_delete")
    }

    @Test("Logic not running, untitled front document, several documents open: the same refusal, Logic untouched")
    func logicStates() async throws {
        let none = Base.FakeLogic()                       // not running: no documents
        try await expectRefused([Self.edit("track_sort")], field: "track_sort", logic: none)
        let untitled = Base.FakeLogic()
        untitled.front = "Untitled"
        try await expectRefused([Self.edit("track_sort")], field: "track_sort", logic: untitled)
        let many = Base.FakeLogic()                       // two instances / windows
        many.open = ["/Users/someone/A.logicx", "/Users/someone/B.logicx"]
        try await expectRefused([Self.edit("send_add")], field: "send_add", logic: many)
    }

    @Test("Korean and English names are refused alike: the file route reads no UI strings")
    func locales() async throws {
        try await expectRefused([Self.edit("track_stack", ["channel": .string("악기 1"), "value": .string("드럼")])], field: "track_stack")
        try await expectRefused([Self.edit("track_stack", ["channel": .string("Inst 1"), "value": .string("Drums")])], field: "track_stack")
    }

    @Test("a project in another file format (older Logic) gets the same refusal")
    func versionGate() async throws {
        try await expectRefused([Self.edit("plugin_remove")], field: "plugin_remove", bytes: Base.projectBytes(format: 2512))
    }

    // MARK: - Write failures on the confirmed path

    @Test("a locked project folder: the write fails honestly and the source is unchanged")
    func lockedFile() async throws {
        let dir = try Base.tempDir()
        let src = try Base.makeProject(in: dir)
        let logic = Base.FakeLogic()
        OfflineProjectEditor.recordOwned(src, ledger: logic.ledger)
        let alt = try OfflineProjectEditor.projectDataURL(src).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: alt.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alt.path) }
        let out = await OfflineProjectEditor.run(
            .init(source: src.path, destination: nil, owned: true, operations: [.pan(channel: "Inst 1", value: 5)]),
            session: logic.session())
        #expect(!out.success)
        #expect(out.json["state"] as? String == "C" && out.json["verified"] as? Bool == false)
        #expect(out.json["error"] as? String == "ax_write_failed")
        #expect(try OfflineProjectEditor.load(src).bytes == Base.projectBytes())
        #expect(logic.log.isEmpty)
    }

    @Test("the backup beside an owned project cannot be written: nothing is edited")
    func backupFailure() async throws {
        let dir = try Base.tempDir()
        let src = try Base.makeProject(in: dir)
        let logic = Base.FakeLogic()
        OfflineProjectEditor.recordOwned(src, ledger: logic.ledger)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let out = await OfflineProjectEditor.run(
            .init(source: src.path, destination: nil, owned: true, operations: [.pan(channel: "Inst 1", value: 5)]),
            session: logic.session())
        #expect(!out.success)
        #expect(out.json["error"] as? String == "ax_write_failed")
        #expect(out.json["write_attempted"] as? Bool == false)
        #expect(out.json["backup"] == nil)
        #expect(try OfflineProjectEditor.load(src).bytes == Base.projectBytes())
        #expect(logic.log.isEmpty)
    }
}
