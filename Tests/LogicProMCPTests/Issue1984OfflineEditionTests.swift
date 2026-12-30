import Foundation
@testable import LogicProMCP
import Testing

/// `offline_edit` asked only desktop Logic for its open documents. On a Mac with only Creator Studio that
/// script does not compile, so every edit was refused.
@Suite("offline edits ask the Logic that runs, or the one that is installed")
struct Issue1984OfflineEditionTests {
    private final class Scripts: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [String] = []
        var all: [String] { lock.withLock { sent } }
        func answer(_ source: String) -> String { lock.withLock { sent.append(source) }; return "/x/Song.logicx" }
        func open(_ path: String, _ edition: String) -> Bool { lock.withLock { sent.append("open \"\(edition)\" \(path)") }; return true }
    }
    private static let desktop = LogicProTarget.desktop.bundleID, studio = LogicProTarget.creatorStudio.bundleID

    @Test func lostFrontDocumentIsReportedBeforeSave() async throws {
        let logic = Issue1906OfflineEditorTests.FakeLogic()
        let reads = Scripts()
        var session = logic.session()
        session.frontDocument = {
            let first = reads.all.isEmpty
            _ = reads.answer("front")
            return first ? logic.front : nil
        }
        var verified: LogicProjectData?
        let result = await OfflineProjectEditor.roundTrip(target: URL(fileURLWithPath: "/x/Song.logicx"),
            ops: [], expected: [:], session: session, verified: &verified)
        #expect(result.failure == "Front document unreadable before save")
        #expect(logic.log == ["open", "close"])
    }

    private func session(running: [String], installed: String, _ scripts: Scripts) -> OfflineProjectEditor.Session {
        .live(router: ChannelRouter(), running: { running }, target: { installed }, script: { scripts.answer($0) },
              launch: { scripts.open($0, $1) })
    }

    @Test func kernelInventoryCountsLiveExecutablesByBundle() {
        let desktop = Self.desktop, studio = Self.studio
        let bundles = ["Logic Pro.app": desktop, "Logic Pro Creator Studio.app": studio,
                       "Alternate.app": desktop, "Foreign.app": "org.other"]
        func inventory(_ lines: String) -> [String]? {
            ProcessUtils.runningLogicBundleIDs(from: lines, registered: []) { bundles[$0.lastPathComponent] }
        }
        let one = "31 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro"
        let two = "32 /Applications/Logic Pro Creator Studio.app/Contents/MacOS/Logic Pro Creator Studio"
        let renamed = "33 /Volumes/Music/Alternate.app/Contents/MacOS/Logic Pro"
        #expect(inventory(one) == [desktop])
        #expect(inventory(one + "\n" + two) == [desktop, studio])
        #expect(inventory(renamed) == [desktop])
        #expect(inventory(one + "\n" + renamed) == [desktop, desktop])
        #expect(inventory("34 /tmp/Foreign.app/Contents/MacOS/Logic Pro") == [])
        #expect(inventory("35 /Applications/Quit.app/Contents/MacOS/Logic Pro") == nil)
        #expect(inventory("36 /usr/bin/other") == [])
        #expect(inventory("") == nil)
    }

    @Test func unresolvedLiveLogicMakesInventoryUnavailable() {
        let lines = "36 /usr/bin/other\n1 /Volumes/Missing.app/Contents/MacOS/Logic Pro"
        #expect(ProcessUtils.runningLogicBundleIDs(from: lines, registered: [1], bundleID: { _ in nil }) == nil)
    }

    @Test func unavailableTableCannotProveDocumentsClosedOrAuthorizeSave() async {
        let scripts = Scripts()
        let live = OfflineProjectEditor.Session.live(router: ChannelRouter(), running: { nil },
            script: { scripts.answer($0) })
        #expect(await live.openDocuments() == nil)
        let saved = await live.save("/x/Song.logicx")
        #expect(!saved)
        #expect(scripts.all.isEmpty)
    }

    @Test func offlineSaveUsesKernelWhenApplicationRegistryIsEmpty() async throws {
        typealias Base = Issue1906OfflineEditorTests
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let source = try Base.makeProject(in: dir)
        let copy = dir.appendingPathComponent("Edited.logicx")
        let logic = Base.FakeLogic()
        let live = OfflineProjectEditor.Session.live(router: ChannelRouter(), running: {
            ProcessUtils.runningLogicBundleIDs(from: "31 /Applications/Renamed.app/Contents/MacOS/Logic Pro", registered: []) {
                $0.lastPathComponent == "Renamed.app" ? Self.desktop : nil
            }
        }, target: { Self.studio }, script: { source in
            guard source.contains(Self.desktop) else { return nil }
            return source.contains("save targetDoc") ? "saved" : logic.front ?? ""
        })
        logic.front = source.path
        #expect(await live.openDocuments() == [source.path])
        logic.front = nil
        var session = logic.session()
        let resave = session.save
        session.openDocuments = live.openDocuments
        session.frontDocument = live.frontDocument
        session.save = { path in
            guard await live.save(path) else { return false }
            return await resave(path)
        }
        let request = OfflineProjectEditor.Request(source: source.path, destination: copy.path, owned: false,
            operations: [.pan(channel: "Inst 1", value: -20)])
        let result = await OfflineProjectEditor.run(request, session: session)
        #expect(result.success, "\(result.json)")
        #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
    }

    @Test func saveReportsTheFailingAppleEventWithoutRetrying() async throws {
        let scripts = Scripts()
        let live = session(running: [Self.desktop], installed: Self.desktop, scripts)
        let saved = await live.save("/x/Song.logicx")
        #expect(!saved)
        let source = try #require(scripts.all.first)
        #expect(source.contains("match_count="))
        #expect(source.contains("path_mismatch"))
        #expect(source.contains("on error number"))
        #expect(source.components(separatedBy: "save targetDoc").count == 2)
        #expect(scripts.all.count == 1)
    }

    @Test("no Logic runs: no document is open, and nothing is asked", arguments: [desktop, studio])
    func noneRuns(installed: String) async {
        let scripts = Scripts()
        let documents = await session(running: [], installed: installed, scripts).openDocuments()
        #expect(documents == [])
        #expect(scripts.all.isEmpty)
    }

    @Test("the edition that runs is asked, and no other is named", arguments: [desktop, studio])
    func theRunningOneIsAsked(edition: String) async {
        let scripts = Scripts()
        let session = session(running: [edition], installed: Self.desktop, scripts)
        #expect(await session.openDocuments() == ["/x/Song.logicx"])
        _ = await session.open("/x/Song.logicx")
        _ = await session.frontDocument()
        _ = await session.save("/x/Song.logicx")
        let save = scripts.all.last ?? ""
        #expect(save.contains("/x/Song.logicx"))
        #expect(save.contains("count of matchingDocs"))
        #expect(save.contains("save targetDoc"))
        #expect(!save.contains("save front document"))
        #expect(scripts.all.count == 4)
        let other = edition == Self.desktop ? Self.studio : Self.desktop
        #expect(scripts.all.allSatisfy { $0.contains("\"\(edition)\"") && !$0.contains(other) })
    }

    @Test("with none running the project opens in the installed edition")
    func opensInTheInstalledEdition() async {
        let scripts = Scripts()
        _ = await session(running: [], installed: Self.studio, scripts).open("/x/Song.logicx")
        // Through open(1): an Apple event would wait for Logic's whole start and be cut off.
        #expect(scripts.all == ["open \"\(Self.studio)\" /x/Song.logicx"])
    }

    @Test("two running Logics leave the open documents unknown", arguments: [[desktop, studio], [studio, studio]])
    func twoRun(running: [String]) async {
        let scripts = Scripts()
        #expect(await session(running: running, installed: Self.desktop, scripts).openDocuments() == nil)
        #expect(scripts.all.isEmpty)
    }
}

private extension OfflineProjectEditor {
    // Give the edition test's fictional document a real bundle for identity checks.
    static func roundTrip(target: URL, ops: [Operation], expected: [String: String],
                          session: Session, verified: inout LogicProjectData?) async
        -> (report: [String: Any], failure: String?, stillOpen: Bool) {
        do {
            let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
            defer { scratch.remove() }
            let bundle = try Issue1906OfflineEditorTests.makeProject(
                in: dir, name: target.deletingPathExtension().lastPathComponent)
            let identity = try itemID(bundle, directory: true)
            return await roundTrip(target: bundle, targetID: identity, ops: ops, expected: expected,
                                   session: session, verified: &verified)
        } catch {
            return ([:], "Could not prepare test project: \(error)", false)
        }
    }
}
