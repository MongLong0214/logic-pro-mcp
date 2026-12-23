import Foundation
@testable import LogicProMCP
import Testing

/// With Logic open, every poll cycle asked for the project's path through a new osascript process.
@Suite("the poller reads the project's path without starting a process")
struct Issue1903PollerSpawnsNoScriptTests {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var value: Int { lock.withLock { calls } }
        func add() { lock.withLock { calls += 1 } }
    }

    @Test("the path comes from Logic's windows; the script runs only when they give none")
    func scriptIsTheException() async {
        let scripts = Count()
        let known = LogicProjectFileReader.Runtime.polling(front: { "/x/A.logicx" }, script: { scripts.add(); return "/x/B.logicx" })
        #expect(await known.currentDocumentPath() == "/x/A.logicx")
        #expect(scripts.value == 0)
        let unknown = LogicProjectFileReader.Runtime.polling(front: { nil }, script: { scripts.add(); return "/x/B.logicx" })
        #expect(await unknown.currentDocumentPath() == "/x/B.logicx")
        #expect(scripts.value == 1)
    }

    @Test("the project in front, not the first one, and none when Logic's windows do not read")
    func frontProject() {
        let a = "/Volumes/lpm/a/Same.logicx", b = "/Volumes/lpm/b/Same.logicx"
        let logic = ProjectLogicModel([.init(path: a, unsaved: false), .init(path: b, unsaved: false)], front: 1)
        #expect(AccessibilityChannel.frontProjectPath(runtime: logic.runtime) == b)
        logic.unread = .windows
        #expect(AccessibilityChannel.frontProjectPath(runtime: logic.runtime) == nil)
    }
}
