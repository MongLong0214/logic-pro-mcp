import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1695: standalone bounce's contract, with the Logic half replaced by a closure that writes (or
/// does not write) the staged file the way Logic would.
@Suite("ProjectBounceContract")
struct ProjectBounceContractTests {
    private static func folder() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bounce-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func params(_ dir: String, _ extra: [String: Value] = [:]) -> [String: Value] {
        var p: [String: Value] = [
            "output_dir": .string(dir), "filename": .string("mix"), "file_type": .string("wav"),
            "bit_depth": .string("24"), "sample_rate": .int(48_000), "timeout_seconds": .int(20),
        ]
        for (k, v) in extra { p[k] = v }
        return p
    }

    @Test func invalidParamsAreRefusedBeforeLogic() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for bad: [String: Value] in [
            ["file_type": .string("mp3")], ["bit_depth": .string("20")], ["sample_rate": .int(22_050)],
            ["range": .string("selection")], ["overwrite": .string("maybe")], ["timeout_seconds": .int(1)],
            ["filename": .string("a/b")], ["output_dir": .string("relative")],
            // BOUNCE-01: a double outside Int's range or with a fraction is refused, never trapped.
            ["sample_rate": .double(1e20)], ["sample_rate": .double(48_000.5)],
        ] {
            let result = await ProjectBounce.run(params: Self.params(dir, bad), project: "/p/a.logicx", execute: { _ in
                Issue.record("Logic was driven for \(bad)"); return .error("{}")
            })
            #expect(!result.isSuccess)
            #expect(result.message.contains("invalid_params"))
        }
    }

    @Test func refuseFailsBeforeAnyDialogWhenTheFileExists() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        FileManager.default.createFile(atPath: dir + "/mix.wav", contents: Data([1]))
        let result = await ProjectBounce.run(params: Self.params(dir), project: "/p/a.logicx", execute: { _ in
            Issue.record("a dialog was opened under overwrite=refuse"); return .error("{}")
        })
        #expect(result.message.contains("\"failure_stage\":\"artifact_exists\""))
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/mix.wav")) == Data([1]))
    }

    @Test("the request reaches the route whole, with the project it names")
    func requestIsRouted() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let result = await ProjectBounce.run(params: Self.params(dir), project: "/p/Same.logicx") { params in
            let request = try? JSONDecoder().decode(ProjectBounce.Request.self, from: Data((params[ProjectBounce.requestKey] ?? "").utf8))
            #expect(request?.projectPath == "/p/Same.logicx")
            #expect(request?.finalPath == dir + "/mix.wav")
            #expect(request?.range == .project)
            return .success("routed")
        }
        #expect(result.message == "routed")
    }

    @Test("the answer has the file's own header and names what differs")
    func answer() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let request = try ProjectBounce.parse(Self.params(dir)).get()
        ExportPanelLogicModel.writePCM(request.finalPath, seconds: 1, rate: 48_000, bits: 16)
        let header = try PCMFileHeader.read(path: request.finalPath).get()
        var outcome = ProjectBounce.Outcome(state: .verified, fired: true, path: request.finalPath, header: header)
        func object() throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(ProjectBounce.envelope(outcome, request).message.utf8)) as? [String: Any])
        }
        #expect(try object()["state"] as? String == "A")
        #expect(try object()["bit_depth"] as? String == "16")
        #expect(try object()["frame_count"] as? Int == 48_000)
        (outcome.state, outcome.stage) = (.uncertain, "file_differs_from_settings")
        #expect(try object()["state"] as? String == "B")
        let retry = try #require(try object()["safe_to_retry"] as? Bool)
        #expect(!retry)
        outcome = ProjectBounce.Outcome(state: .refused, stage: "folder_sheet_stays", fired: false, path: request.finalPath)
        do {
            let held = try object()["safe_to_retry"] as? Bool == false
            #expect(held)
        }
    }
}
