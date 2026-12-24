import Foundation
@testable import LogicProMCP
import Testing

/// With Logic open, every poll cycle asked for the project's path through a new osascript process.
@Suite("the poller reads the project's path without starting a process")
struct Issue1903PollerSpawnsNoScriptTests {
    @Test("a window outage never reuses the old path and the next readable front project wins")
    func frontProject() async {
        let a = "/Volumes/lpm/a/Same.logicx", b = "/Volumes/lpm/b/Same.logicx"
        let logic = ProjectLogicModel([.init(path: a, unsaved: false), .init(path: b, unsaved: false)], front: 1)
        let reader = LogicProjectFileReader.Runtime.polling(front: {
            AccessibilityChannel.frontProjectPath(runtime: logic.runtime)
        })
        #expect(await reader.currentDocumentPath() == b)
        logic.unread = .windows
        for _ in 0..<20 {
            #expect(await reader.currentDocumentPath() == nil)
        }
        logic.front = 0
        logic.unread = nil
        #expect(await reader.currentDocumentPath() == a)
    }
}
