import Foundation
import Testing
@testable import LogicProMCP

struct OfflineEditDataLossTests {
    private typealias Base = Issue1906OfflineEditorTests
    private typealias Editor = OfflineProjectEditor

    private struct Project {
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

        func run(_ session: Editor.Session, destination: URL? = nil) async -> Editor.Outcome {
            await Editor.run(.init(source: url.path, destination: destination?.path, owned: destination == nil,
                                   operations: [.tempo(bpm: 110)]), session: session)
        }

        func checkBackup(_ out: Editor.Outcome) throws {
            let path = try #require(out.json["backup"] as? String)
            #expect(try Data(contentsOf: Editor.projectDataURL(URL(fileURLWithPath: path))) == original)
        }
    }

    @Test func ownedEdit() async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let out = await p.run(p.logic.session())
        #expect(out.success)
        #expect(try Editor.load(p.url).tempo()?.bpm == 110)
        try p.checkBackup(out)
    }

    @Test func restoresOwnResave() async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        p.logic.resave = { _ in Base.projectBytes(tempos: [123]) }
        let out = await p.run(p.logic.session())
        #expect(!out.success)
        #expect(try #require(out.json["restored_from_backup"] as? Bool))
        #expect(try #require(out.json["ownership_kept"] as? Bool))
        #expect(Editor.isOwned(p.url, ledger: p.logic.ledger))
        #expect(try Data(contentsOf: p.file) == p.original)
        try p.checkBackup(out)
    }

    @Test func leftOpenBlocksRestore() async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        p.logic.closeFails = true
        let out = await p.run(p.logic.session())
        #expect(out.json["error"] as? String == "document_left_open")
        #expect(!(try #require(out.json["restored_from_backup"] as? Bool)))
        #expect(try Editor.load(p.url).tempo()?.bpm == 110)
        try p.checkBackup(out)
    }

    @Test(arguments: [true, false])
    func initialInventory(unavailable: Bool) async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        var session = p.logic.session()
        session.openDocuments = { unavailable ? nil : [p.url.path] }
        let out = await p.run(session)
        #expect(out.json["error"] as? String == (unavailable ? "readback_unavailable" : "invalid_params"))
        #expect(out.json["backup"] == nil)
        #expect(try Data(contentsOf: p.file) == p.original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: p.scratch.url.path).count == 1)
    }

    @Test(arguments: [true, false], [true, false])
    func commitInventory(unavailable: Bool, owned: Bool) async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let target = owned ? p.url : p.scratch.url.appendingPathComponent("Copy.logicx")
        var session = p.logic.session()
        session.openDocuments = {
            let files = try? FileManager.default.contentsOfDirectory(atPath: p.scratch.url.path)
            guard files?.count == 1 else { return unavailable ? nil : [target.path] }
            return []
        }
        let out = await p.run(session, destination: owned ? nil : target)
        #expect(!out.success)
        #expect(p.logic.log.isEmpty)
        #expect(try Data(contentsOf: Editor.projectDataURL(target)) == p.original)
        if owned {
            try p.checkBackup(out)
            let path = try #require(out.json["backup"] as? String)
            #expect(try #require(out.json["hint"] as? String).contains(path))
        }
    }

    @Test func inventoryAfterMedia() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let url = try Base.makeProject(in: dir, bytes: Issue1906OfflineRegionsTests.audioProjectBytes())
        let wav = dir.appendingPathComponent("Clap.wav")
        try Data(Issue1906OfflineRegionsTests.wav()).write(to: wav)
        let logic = Base.FakeLogic()
        Editor.recordOwned(url, ledger: logic.ledger)
        let request = try Editor.parse(["source": url.path, "owned": true, "edits": [
            ["field": "import_wav", "region": "#1", "tick": 80000, "value": wav.path] as [String: Any]]])
        var session = logic.session()
        session.openDocuments = {
            FileManager.default.fileExists(atPath: url.appendingPathComponent("Media/Audio Files/Clap.wav").path)
                ? [url.path] : []
        }
        let out = await Editor.run(request, session: session)
        #expect(!out.success)
        let backup = try #require(out.json["backup"] as? String)
        #expect(FileManager.default.contentsEqual(atPath: url.path, andPath: backup))
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent("Media").path))
    }

    enum Change: Sendable, CaseIterable { case duringVerification, afterClose, beforeSwap, damagedStage, replacedDirectory, extraAlternative }

    @Test(arguments: Change.allCases)
    func failedRecoveryKeepsBoth(change: Change) async throws {
        let p = try Project()
        defer { p.scratch.remove() }
        let user = Data(Base.projectBytes(tempos: [138]))
        var session = p.logic.session()
        p.logic.tempo = 90 // fail live verification before Logic saves
        switch change {
        case .duringVerification:
            session.liveTempo = {
                try? user.write(to: p.file, options: .atomic)
                return 90
            }
        case .afterClose:
            p.logic.tempo = 110
            session.openDocuments = {
                if !p.logic.closedPaths.isEmpty { try? user.write(to: p.file, options: .atomic) }
                return []
            }
        case .beforeSwap:
            session.beforeRestoreSwap = { try user.write(to: p.file, options: .atomic) }
        case .damagedStage:
            session.beforeStageCheck = { try Data().write(to: Editor.projectDataURL($0)) }
        case .replacedDirectory:
            session.beforeStageCheck = { _ in
                let moved = p.scratch.url.appendingPathComponent("Moved.logicx")
                try FileManager.default.moveItem(at: p.url, to: moved)
                try FileManager.default.copyItem(at: moved, to: p.url)
            }
        case .extraAlternative:
            session.beforeStageCheck = { _ in
                try FileManager.default.createDirectory(at: p.url.appendingPathComponent("Alternatives/001"),
                                                        withIntermediateDirectories: false)
            }
        }
        let out = await p.run(session)
        #expect(!out.success)
        #expect(!(try #require(out.json["restored_from_backup"] as? Bool)))
        let reason = try #require(out.json["restore_error"] as? String)
        #expect(!reason.isEmpty)
        if change == .beforeSwap { #expect(reason.contains("Swapped back")) }
        let hint = try #require(out.json["hint"] as? String)
        let backup = try #require(out.json["backup"] as? String)
        #expect(hint.contains(Editor.canonical(p.url).path))
        #expect(hint.contains(backup))
        try p.checkBackup(out)
        var edited = try LogicProjectData(bytes: Base.projectBytes())
        try edited.setTempo(110)
        let expected = [Change.duringVerification, .afterClose, .beforeSwap].contains(change) ? user : Data(edited.bytes)
        #expect(try Data(contentsOf: p.file) == expected)
    }

    @Test func processTable() async {
        let id = LogicProTarget.desktop.bundleID
        let one = "42 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro"
        func inventory(_ table: String, resolved: Bool = true) async -> [String]? {
            let ids = ProcessUtils.runningLogicBundleIDs(from: table) { _, bundle in resolved ? bundle == id : nil }
            let session = Editor.Session.live(router: ChannelRouter(), running: { ids }, script: { _ in "/Song.logicx" })
            return await session.openDocuments()
        }
        #expect(await inventory("1 /sbin/launchd") == [])
        #expect(await inventory(one) == ["/Song.logicx"])
        #expect(await inventory(one + "\n43 Logic Pro") == nil)
        #expect(await inventory("42 Logic Pro", resolved: false) == nil)
        #expect(await inventory("") == nil)
    }
}
