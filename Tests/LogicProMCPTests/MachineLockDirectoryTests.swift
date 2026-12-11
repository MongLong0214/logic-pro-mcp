import Foundation
import Testing
@testable import LogicProMCP

struct MachineLockDirectoryTests {
    @Test func testProcessNeverUsesTheSharedGotoLock() {
        let shared = FileManager.default.temporaryDirectory.standardizedFileURL.path
        #expect(MachineLockDirectory.testFrameworkIsLoaded())
        let goto = (AccessibilityChannel.goToPositionDialogExecutionLockPath as NSString).deletingLastPathComponent
        #expect(URL(fileURLWithPath: goto).standardizedFileURL.path != shared)
    }

    @Test func testProcessNeverUsesTheSharedVirtualMIDILocks() {
        let shared = FileManager.default.temporaryDirectory.standardizedFileURL
        for (path, name) in [
            (VirtualMIDIEndpointOwnershipLock.groupLockPath, "logic-pro-mcp-virtual-midi-group-ownership.lock"),
            (VirtualMIDIEndpointOwnershipLock.creationLockPath, "logic-pro-mcp-virtual-midi-ownership.lock"),
        ] {
            let production = shared.appendingPathComponent(name).path
            #expect(URL(fileURLWithPath: path).standardizedFileURL.path != production)
        }
    }

    @Test func serverProcessUsesTheSharedDirectory() {
        let shared = FileManager.default.temporaryDirectory.standardizedFileURL.path
        #expect(MachineLockDirectory.resolve(isTestProcess: false, processID: 1).standardizedFileURL.path == shared)
    }

    /// Two processes started with different arguments (one carrying `.xctest` in an argument)
    /// contend for one lock file: the second is refused while the first holds it.
    @Test func secondProcessIsRefusedWhateverItsLaunchArguments() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("lpm-lock-contention-\(UUID().uuidString).lock").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = ["-c", """
            import fcntl, os, sys, time
            fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            print("held", flush=True)
            time.sleep(30)
            """, path, "session.xctest.backup"]
        let out = Pipe()
        holder.standardOutput = out
        try holder.run()
        defer { holder.terminate(); holder.waitUntilExit() }
        let line = String(data: out.fileHandleForReading.availableData, encoding: .utf8) ?? ""
        try #require(line.contains("held"))
        #expect(AccessibilityChannel.GoToPositionDialogExecutionLock.acquire(path: path) == nil)
        holder.terminate(); holder.waitUntilExit()
        let lock = AccessibilityChannel.GoToPositionDialogExecutionLock.acquire(path: path)
        #expect(lock != nil)
        lock?.release()
    }
}
