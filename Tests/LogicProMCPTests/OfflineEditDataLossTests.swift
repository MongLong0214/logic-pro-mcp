import Darwin
import Foundation
import Testing
@testable import LogicProMCP

struct OfflineEditDataLossTests {
    private typealias Base = Issue1906OfflineEditorTests
    private typealias Editor = OfflineProjectEditor

    private struct Project: Sendable {
        let scratch: TestScratch
        let url: URL
        let file: URL
        let logic = Base.FakeLogic()
        let original = Data(Base.projectBytes())

        init() throws {
            let (dir, scratch) = try Base.tempDir()
            self.scratch = scratch
            url = try Base.makeProject(in: dir)
            file = try Editor.projectDataURL(url)
            logic.tempo = 110
            #expect(Editor.recordOwned(url, ledger: logic.ledger))
        }

        func run(_ session: Editor.Session, destination: URL? = nil, bpm: Double = 110) async -> Editor.Outcome {
            await Editor.run(.init(source: url.path, destination: destination?.path, owned: destination == nil,
                                   operations: [.tempo(bpm: bpm)]), session: session)
        }

        func sibling(_ out: Editor.Outcome, key: String = "copy") throws -> URL {
            let path = try #require(out.json[key] as? String)
            let other = URL(fileURLWithPath: path)
            #expect(other.deletingLastPathComponent().path == url.deletingLastPathComponent().path)
            #expect(other.lastPathComponent.hasPrefix("P.offline-copy-"))
            #expect(FileManager.default.fileExists(atPath: path))
            return other
        }

        func inode() throws -> NSNumber {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try #require(attributes[.systemFileNumber] as? NSNumber)
        }
    }

    @Test func successiveEdits() async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        for bpm in [110.0, 122.0] {
            let before = try Data(contentsOf: p.file)
            p.logic.tempo = bpm
            let out = await p.run(p.logic.session(), bpm: bpm)
            #expect(out.success)
            #expect(try Editor.load(p.url).tempo()?.bpm == bpm)
            let backup = try p.sibling(out, key: "backup")
            #expect(try Data(contentsOf: Editor.projectDataURL(backup)) == before)
            #expect(Editor.isOwned(p.url, ledger: p.logic.ledger))
        }
    }

    @Test(arguments: [1, 2])
    func verificationFailure(round: Int) async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let id = try p.inode()
        let logic = p.logic
        logic.resave = { [unowned logic] in logic.closedPaths.count + 1 == round ? Base.projectBytes(tempos: [123]) : $0 }
        let out = await p.run(logic.session())
        #expect(!out.success)
        #expect(logic.closedPaths.count == round)
        #expect(try #require(out.json["project_unchanged"] as? Bool))
        #expect(!(try #require(out.json["restored_from_backup"] as? Bool)))
        #expect(out.json["backup"] == nil)
        #expect(try p.inode() == id)
        #expect(try Data(contentsOf: p.file) == p.original)
        let copy = try p.sibling(out)
        #expect(try Editor.load(copy).tempo()?.bpm == 123)
    }

    enum Save: CaseIterable, Sendable { case first, second, close, beforeSwap, displaced, installed, swapBackFails }

    @Test(arguments: Save.allCases)
    func concurrentSave(at: Save) async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let user = Data(Base.projectBytes(tempos: [138]))
        var session = p.logic.session()
        let close = session.close, exchange = session.exchange
        session.liveTempo = {
            if (at == .first && p.logic.closedPaths.isEmpty) || (at == .second && p.logic.closedPaths.count == 1) {
                try? user.write(to: p.file, options: .atomic)
            }
            return 110
        }
        session.close = { path in
            if at == .close && p.logic.closedPaths.isEmpty { try? user.write(to: p.file, options: .atomic) }
            return await close(path)
        }
        session.exchange = { source, copy in
            // On a reverse exchange the verified edit is already at source.
            if (try? Editor.load(source).tempo()?.bpm) == 110 {
                return at == .swapBackFails ? EIO : exchange(source, copy)
            }
            if at == .beforeSwap || at == .swapBackFails { try? user.write(to: p.file, options: .atomic) }
            let code = exchange(source, copy)
            if at == .displaced { try? user.write(to: Editor.projectDataURL(copy), options: .atomic) }
            if at == .installed { try? user.write(to: p.file, options: .atomic) }
            return code
        }
        let out = await p.run(session)
        #expect(out.json["error"] as? String == "stale_snapshot")
        let other = try p.sibling(out)
        let saved = at == .swapBackFails ? other : p.url
        #expect(try Data(contentsOf: Editor.projectDataURL(saved)) == user)
        if at == .installed {
            #expect(try Data(contentsOf: Editor.projectDataURL(other)) == p.original)
        } else {
            #expect(try Editor.load(at == .swapBackFails ? p.url : other).tempo()?.bpm == 110)
        }
        if at == .swapBackFails {
            let hint = try #require(out.json["hint"] as? String)
            #expect(hint.contains(other.path) && hint.contains(p.url.path))
        }
    }

    enum Refusal: CaseIterable, Sendable { case open, unknown, unsupported, copyDamaged }

    @Test(arguments: Refusal.allCases)
    func cannotInstall(reason: Refusal) async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let id = try p.inode()
        var session = p.logic.session()
        if reason == .unsupported {
            session.exchange = { _, _ in ENOTSUP }
        } else {
            session.openDocuments = {
                guard p.logic.closedPaths.count == 2 else { return [] }
                if p.logic.log.last == "close" { // The second round still has to prove its own copy closed.
                    p.logic.log.append("closed")
                    return []
                }
                if reason == .copyDamaged {
                    let all = try? FileManager.default.contentsOfDirectory(at: p.scratch.url, includingPropertiesForKeys: nil)
                    if let copy = all?.first(where: { $0.lastPathComponent.contains("offline-copy") }),
                       let file = try? Editor.projectDataURL(copy) { try? Data([0]).write(to: file) }
                    return []
                }
                return reason == .open ? [p.url.path] : nil
            }
        }
        let out = await p.run(session)
        #expect(!out.success)
        #expect(try #require(out.json["project_unchanged"] as? Bool))
        #expect(try p.inode() == id)
        #expect(try Data(contentsOf: p.file) == p.original)
        let copy = try p.sibling(out)
        if reason != .copyDamaged { #expect(try Editor.load(copy).tempo()?.bpm == 110) }
        #expect(try #require(out.json["hint"] as? String).contains(copy.path))
    }

    @Test func nothingIsInstalledAfterTheCallEnded() async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let id = try p.inode()
        var session = p.logic.session()
        session.openDocuments = {
            if p.logic.closedPaths.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            return []
        }
        let work = Task { [session] in
            let out = await p.run(session)
            return [out.json["error"] as? String, out.json["copy"] as? String]
        }
        let out = await work.value
        #expect(out[0] == "timeout")
        #expect(try p.inode() == id)
        #expect(try Data(contentsOf: p.file) == p.original)
        #expect(try Editor.load(URL(fileURLWithPath: #require(out[1]))).tempo()?.bpm == 110)
    }

    @Test func ownershipOfOtherProjectsIsKept() throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let disk = p.scratch.url.appendingPathComponent("Disk"), away = p.scratch.url.appendingPathComponent("Away")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        let other = try Base.makeProject(in: disk, name: "Other")
        #expect(Editor.recordOwned(other, ledger: p.logic.ledger))
        try FileManager.default.moveItem(at: disk, to: away)
        #expect(Editor.recordOwned(p.url, ledger: p.logic.ledger))
        #expect(!Editor.isOwned(other, ledger: p.logic.ledger))
        try FileManager.default.moveItem(at: away, to: disk)
        #expect(Editor.isOwned(other, ledger: p.logic.ledger))
        #expect(!Editor.recordOwned(p.url, ledger: URL(fileURLWithPath: "/dev/null/ledger.txt")))
    }

    @Test(arguments: [true, false])
    func mediaStaysWithItsProject(replaced: Bool) async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let url = try Base.makeProject(in: dir, bytes: Issue1906OfflineRegionsTests.audioProjectBytes())
        let wav = dir.appendingPathComponent("Clap.wav")
        try Data(Issue1906OfflineRegionsTests.wav()).write(to: wav)
        let media = url.appendingPathComponent("Media/Audio Files")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let recording = media.appendingPathComponent("tone.wav")
        try Data([1]).write(to: recording)
        let logic = Base.FakeLogic()
        Editor.recordOwned(url, ledger: logic.ledger)
        let request = try Editor.parse(["source": url.path, "owned": true, "edits": [
            ["field": "import_wav", "region": "#1", "tick": 80000, "value": wav.path] as [String: Any]]])
        logic.resave = { bytes in
            if replaced { try? Data([2]).write(to: recording, options: .atomic) }
            return bytes
        }
        let out = await Editor.run(request, session: logic.session())
        #expect(try Data(contentsOf: recording) == Data([replaced ? 2 : 1]))
        if replaced {
            #expect(!out.success)
            #expect(out.json["error"] as? String == "stale_snapshot")
            #expect(!FileManager.default.fileExists(atPath: media.appendingPathComponent("Clap.wav").path))
            return
        }
        #expect(out.success)
        let backup = try #require(out.json["backup"] as? String)
        let old = URL(fileURLWithPath: backup).appendingPathComponent("Media/Audio Files")
        #expect(!FileManager.default.fileExists(atPath: old.appendingPathComponent("Clap.wav").path))
        let imported = try Data(contentsOf: media.appendingPathComponent("Clap.wav"))
        #expect(try Data(contentsOf: wav) == imported)
    }

    @Test(arguments: [true, false], ["Alternatives", "Alternatives/000", "Alternatives/000/ProjectData"])
    func linkedComponent(owned: Bool, component: String) async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let other = try Base.makeProject(in: p.scratch.url, name: "Other")
        let link = p.url.appendingPathComponent(component)
        try FileManager.default.moveItem(at: link, to: p.scratch.url.appendingPathComponent("Original"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other.appendingPathComponent(component))
        let out = await p.run(p.logic.session(), destination: owned ? nil : p.scratch.url.appendingPathComponent("E.logicx"))
        #expect(!out.success)
        #expect(p.logic.log.isEmpty)
        #expect(try Data(contentsOf: Editor.projectDataURL(other)) == p.original)
    }

    @Test func processTable() async {
        let id = LogicProTarget.desktop.bundleID
        let one = "42 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro"
        func inventory(_ table: String, registered: Set<pid_t> = []) async -> [String]? {
            let ids = ProcessUtils.runningLogicBundleIDs(from: table, registered: registered) { app in
                app.lastPathComponent == "Logic Pro.app" ? id : nil
            }
            let session = Editor.Session.live(router: ChannelRouter(), running: { ids }, script: { _ in "/Song.logicx" })
            return await session.openDocuments()
        }
        #expect(await inventory("1 /sbin/launchd") == [])
        #expect(await inventory(one, registered: [42]) == ["/Song.logicx"])
        #expect(await inventory(one + "\n43 /Other/Logic Pro.app/Contents/MacOS/Logic Pro") == nil)
        #expect(await inventory("44 Logic Pro") == nil)
        #expect(await inventory("44 /Unknown.app/Contents/MacOS/Logic Pro") == nil)
        #expect(await inventory("") == nil)
        #expect(await inventory(one, registered: [42, 46]) == nil)
        #expect(await inventory("45 /tmp/Logic Pro") == [])
    }
}
