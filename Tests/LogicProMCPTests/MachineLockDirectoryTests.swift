import Foundation
import Testing
@testable import LogicProMCP

struct MachineLockDirectoryTests {
    @Test func testProcessNeverUsesTheSharedLockFiles() {
        let shared = FileManager.default.temporaryDirectory.standardizedFileURL.path
        #expect(MachineLockDirectory.url.standardizedFileURL.path != shared)
        let goto = (AccessibilityChannel.goToPositionDialogExecutionLockPath as NSString).deletingLastPathComponent
        #expect(URL(fileURLWithPath: goto).standardizedFileURL.path != shared)
    }

    @Test func serverProcessUsesTheSharedDirectory() {
        let shared = FileManager.default.temporaryDirectory.standardizedFileURL.path
        #expect(MachineLockDirectory.resolve(isTestProcess: false, processID: 1).standardizedFileURL.path == shared)
    }
}
