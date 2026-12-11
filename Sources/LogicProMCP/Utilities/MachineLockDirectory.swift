import Foundation
import MachO

/// Directory for the machine-wide goto-position dialog lock. A server process uses the shared
/// temporary directory, which is what makes the lock cross-process. A process that has a test
/// bundle or test framework loaded (XCTest or Swift Testing) gets its own per-process directory, so a hung or
/// orphaned test run never holds the lock a running server needs. Launch arguments play no part:
/// a server is a server whatever it was started with.
///
/// The virtual MIDI ownership locks stay shared on purpose: they guard real CoreMIDI endpoints,
/// fake-runtime tests inject their own lock through `VirtualMIDIEndpointRuntime`, and the real
/// CoreMIDI smoke tests must contend with a running server.
enum MachineLockDirectory {
    static let url: URL = resolve(isTestProcess: testFrameworkIsLoaded(), processID: getpid())

    static func resolve(isTestProcess: Bool, processID: Int32) -> URL {
        let shared = FileManager.default.temporaryDirectory
        guard isTestProcess else { return shared }
        let dir = shared.appendingPathComponent("logic-pro-mcp-test-locks-\(processID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func testFrameworkIsLoaded() -> Bool {
        if NSClassFromString("XCTestCase") != nil { return true }
        for index in 0..<_dyld_image_count() {
            guard let name = _dyld_get_image_name(index) else { continue }
            let path = String(cString: name)
            // `swift test` links Swift Testing statically into the test bundle, so the bundle
            // image itself is the reliable marker. A server never loads an `.xctest` bundle.
            if path.contains(".xctest/Contents/") || path.contains("/Testing.framework/")
                || path.contains("/XCTest.framework/") {
                return true
            }
        }
        return false
    }
}
