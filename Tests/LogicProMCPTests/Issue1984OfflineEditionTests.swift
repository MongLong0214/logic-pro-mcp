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
