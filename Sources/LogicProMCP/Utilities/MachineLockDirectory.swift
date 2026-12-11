import Foundation

/// Directory for the machine-wide advisory lock files (goto-position dialog, virtual MIDI ownership).
/// A server process uses the shared temporary directory, which is what makes those locks
/// cross-process. A test process (it runs a loaded `.xctest` bundle) gets its own per-process directory, so a hung or
/// orphaned test run never holds a lock that a running server needs.
enum MachineLockDirectory {
    static let url: URL = resolve(isTestProcess: isTestProcess, processID: getpid())

    private static var isTestProcess: Bool {
        NSClassFromString("XCTestCase") != nil
            || Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
            || ProcessInfo.processInfo.arguments.contains { $0.contains(".xctest") }
    }

    static func resolve(isTestProcess: Bool, processID: Int32) -> URL {
        let shared = FileManager.default.temporaryDirectory
        guard isTestProcess else { return shared }
        let dir = shared.appendingPathComponent("logic-pro-mcp-test-locks-\(processID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
