import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// `midi.import_file` with a file the caller names: read once, checked, copied; Logic sees only the copy.
@Suite("#1697 import a MIDI file the caller names")
struct Issue1697ImportCallerFileTests {
    /// Stands for the Accessibility channel: keeps the path it is given and the bytes that lie there at that moment.
    private actor Importer: Channel {
        nonisolated let id: ChannelID = .accessibility
        private(set) var seen: [(path: String, bytes: Data?)] = []
        private let meanwhile: @Sendable () -> Void
        init(meanwhile: @escaping @Sendable () -> Void) { self.meanwhile = meanwhile }
        func start() async throws {}
        func stop() async {}
        func healthCheck() async -> ChannelHealth { .healthy(detail: "test") }
        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            meanwhile()
            let path = params["path"] ?? ""
            seen.append((path, FileManager.default.contents(atPath: path)))
            return .success(HonestContract.encodeStateA(extras: ["requested": path, "observed_delta": 1]))
        }
    }

    private static let song = twoTrackMIDIFile

    private struct Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-1697-\(UUID().uuidString)")
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    private func run(_ path: String, meanwhile: @escaping @Sendable () -> Void = {}) async -> (reply: [String: Any], failed: Bool, seen: [(path: String, bytes: Data?)]) {
        let router = ChannelRouter(), importer = Importer(meanwhile: meanwhile)
        await router.register(importer)
        let result = await MIDIDispatcher.handle(command: "import_file", params: ["path": .string(path)], router: router, cache: StateCache())
        return (sharedJSONObject(sharedToolText(result)) ?? [:], result.isError == true, await importer.seen)
    }

    @Test("a good file is imported from a copy that is gone afterwards, and the reply counts the file", arguments: ["song.mid", "song.MIDI"])
    func good(name: String) async throws {
        let folder = try Folder(); defer { folder.remove() }
        let file = folder.url.appendingPathComponent(name)
        try Self.song.write(to: file)
        let (reply, failed, seen) = await run(file.path)
        #expect(!failed && reply["state"] as? String == "A" && reply["requested"] as? String == file.path, "\(reply)")
        #expect(reply["tracks_in_file"] as? Int == 2 && reply["notes_in_file"] as? Int == 2)
        let copy = try #require(seen.first)
        #expect(seen.count == 1 && copy.bytes == Self.song && copy.path != file.path && copy.path.hasSuffix(".mid"))
        #expect(!FileManager.default.fileExists(atPath: copy.path) && FileManager.default.fileExists(atPath: file.path))
    }

    @Test("a file that changes after the check is imported as it was read")
    func changed() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let file = folder.url.appendingPathComponent("song.mid")
        try Self.song.write(to: file)
        let seen = await run(file.path, meanwhile: { try? Data("something else".utf8).write(to: file) }).seen
        #expect(seen.first?.bytes == Self.song)
    }

    @Test("a folder, a pipe, a renamed text file, a too big one, another name and a missing one send nothing",
          arguments: ["folder.mid", "pipe.mid", "text.mid", "big.mid", "song.txt", "missing.mid", "relative.mid"])
    func refused(name: String) async throws {
        let folder = try Folder(); defer { folder.remove() }
        let file = folder.url.appendingPathComponent(name)
        switch name {
        case "folder.mid": try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        case "pipe.mid": #expect(mkfifo(file.path, 0o600) == 0)
        case "text.mid": try Data("not music".utf8).write(to: file)
        case "big.mid": try (Self.song + Data(count: CallerMIDIFile.limit)).write(to: file)
        case "song.txt": try Self.song.write(to: file)
        default: break
        }
        let (reply, failed, seen) = await run(name == "relative.mid" ? name : file.path)
        #expect(failed && seen.isEmpty && reply["state"] as? String == "C", "\(reply)")
        let attempted = try #require(reply["write_attempted"] as? Bool), hint = try #require(reply["hint"] as? String)
        #expect(!attempted)
        #expect(hint.contains("Nothing was sent to Logic"))
    }
}
