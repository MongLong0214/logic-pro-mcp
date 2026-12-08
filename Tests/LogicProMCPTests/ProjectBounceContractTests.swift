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

    /// Writes a real PCM file at the staged path with `afconvert` from a system sound, as Logic would.
    private static func writePCM(_ path: String, format: [String]) {
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        gen.arguments = format + ["/System/Library/Sounds/Tink.aiff", path]
        try? gen.run(); gen.waitUntilExit()
    }

    private static func path(_ result: ChannelResult) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any]
        return object?["path"] as? String
    }

    private static func stagedPath(_ p: [String: String]) -> String { p[ProjectBounce.stagedPathKey] ?? "" }

    @Test func invalidParamsAreRefusedBeforeLogic() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for bad: [String: Value] in [
            ["file_type": .string("mp3")], ["bit_depth": .string("20")], ["sample_rate": .int(22_050)],
            ["range": .string("selection")], ["overwrite": .string("maybe")], ["timeout_seconds": .int(1)],
            ["filename": .string("a/b")], ["output_dir": .string("relative")],
        ] {
            let result = await ProjectBounce.run(params: Self.params(dir, bad), execute: { _ in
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
        let result = await ProjectBounce.run(params: Self.params(dir), execute: { _ in
            Issue.record("a dialog was opened under overwrite=refuse"); return .error("{}")
        })
        #expect(result.message.contains("\"failure_stage\":\"artifact_exists\""))
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/mix.wav")) == Data([1]))
    }

    @Test func successReportsTheHeaderNotTheRequest() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // Logic is asked for 24-bit WAV; it "writes" 16-bit. The answer must say 16 and not claim State A.
        let result = await ProjectBounce.run(params: Self.params(dir), execute: { p in
            Self.writePCM(Self.stagedPath(p), format: ["-f", "WAVE", "-d", "LEI16@48000"])
            return .success(#"{"success":true,"bounce_fired":true}"#)
        }, sleep: { _ in })
        let text = result.message
        #expect(text.contains("\"bit_depth\":\"16\""))
        #expect(text.contains("\"state\":\"B\""))
        #expect(FileManager.default.fileExists(atPath: dir + "/mix.wav"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains("--lpmcp-") }
        #expect(leftovers.isEmpty)
    }

    @Test func matchingHeaderIsStateA() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let result = await ProjectBounce.run(params: Self.params(dir, ["file_type": .string("caf"), "bit_depth": .string("32f")]),
                                             execute: { p in
            Self.writePCM(Self.stagedPath(p), format: ["-f", "caff", "-d", "LEF32@48000"])
            return .success(#"{"success":true,"bounce_fired":true}"#)
        }, sleep: { _ in })
        #expect(result.isSuccess)
        #expect(result.message.contains("\"state\":\"A\""))
        #expect(result.message.contains("\"source\":\"file_header\""))
        #expect(Self.path(result) == dir + "/mix.caf")
    }

    @Test func uniqueAndReplace() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        FileManager.default.createFile(atPath: dir + "/mix.wav", contents: Data([1]))
        let write: ProjectBounce.Execute = { p in
            Self.writePCM(Self.stagedPath(p), format: ["-f", "WAVE", "-d", "LEI24@48000"])
            return .success(#"{"success":true,"bounce_fired":true}"#)
        }
        let unique = await ProjectBounce.run(params: Self.params(dir, ["overwrite": .string("unique")]), execute: write, sleep: { _ in })
        #expect(Self.path(unique) == dir + "/mix 2.wav")
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/mix.wav")) == Data([1]))
        let replace = await ProjectBounce.run(params: Self.params(dir, ["overwrite": .string("replace")]), execute: write, sleep: { _ in })
        #expect(replace.message.contains("\"replaced_existing\":true"))
        #expect(try PCMFileHeader.read(path: dir + "/mix.wav").get().bitDepth == "24")
    }

    @Test func timeoutIsNamedStateCAndLeavesNoFile() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let result = await ProjectBounce.run(params: Self.params(dir), execute: { p in
            // Logic left a partial file and the helper ran out of budget.
            FileManager.default.createFile(atPath: Self.stagedPath(p), contents: Data([0, 1, 2]))
            return .error(#"{"success":false,"error":"bounce_timed_out","bounce_fired":true}"#)
        })
        #expect(!result.isSuccess)
        #expect(result.message.contains("\"failure_stage\":\"bounce_timed_out\""))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir).isEmpty)
    }
}
