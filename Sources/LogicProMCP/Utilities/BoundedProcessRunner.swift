import Foundation

/// Runs child processes with a hard timeout and concurrent stdout/stderr drain.
///
/// This is the only safe pattern for production subprocesses in the server:
/// reading pipes after `waitUntilExit()` can deadlock once a child fills an OS
/// pipe buffer, and cooperative Swift task cancellation cannot kill a blocked
/// external process.
enum BoundedProcessRunner {
    static let defaultOutputLimitBytes = 1_048_576
    /// Test seam: sees every executable and argument list about to be spawned, from any task,
    /// detached ones included (#1683).
    nonisolated(unsafe) static var spawnObserver: (@Sendable (String, [String]) -> Void)?

    struct Output: Equatable, Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let stdoutTruncated: Bool
        let stderrTruncated: Bool
    }

    enum Result: Equatable, Sendable {
        case completed(Output)
        case timedOut
        case spawnFailed(String)

        var output: Output? {
            if case let .completed(value) = self { return value }
            return nil
        }
    }

    /// True inside a test bundle. A unit test must never reach the real Logic: a real
    /// `osascript` there launched Logic Pro during a filtered `swift test` (2026-12-19).
    /// `swift test` runs the bundle in `swiftpm-testing-helper` or `xctest` with the `.xctest`
    /// path on the command line; `Bundle.allBundles` alone missed it (2026-12-19 run).
    static let isTestProcess: Bool = {
        let info = ProcessInfo.processInfo
        if ["xctest", "swiftpm-testing-helper"].contains(info.processName) { return true }
        if info.arguments.contains(where: { $0.contains(".xctest") }) { return true }
        if info.environment["XCTestConfigurationFilePath"] != nil
            || info.environment["XCTestBundlePath"] != nil { return true }
        return (Bundle.allBundles + Bundle.allFrameworks).contains { $0.bundlePath.hasSuffix(".xctest") }
    }()

    /// Every osascript spawn refused in a test process, for the guard's own test.
    nonisolated(unsafe) static var blockedAppleScriptSpawns: [[String]] = []
    /// Installed by the test target: records an issue on the test that tried to spawn, so a
    /// blocked real-app call fails that test instead of passing silently.
    nonisolated(unsafe) static var blockedSpawnHandler: (@Sendable ([String]) -> Void)?
    /// Tests run in parallel: the spawn record and the handler read are serialized.
    private static let blockedSpawnLock = NSLock()

    /// A script that talks to Logic or drives the UI through System Events. A self-contained one
    /// (`return 1`, a compile error) touches no app and stays allowed in tests.
    static func addressesTheRealApp(_ argument: String) -> Bool {
        let lowered = argument.lowercased()
        return (LogicProVariantPolicy.builtIn.map(\.bundleID) + ["logic pro", "system events", "creator studio"]).contains { lowered.contains($0) }
    }

    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        outputLimitBytes: Int = defaultOutputLimitBytes
    ) -> Result {
        spawnObserver?(executable, arguments)
        if isTestProcess, (executable as NSString).lastPathComponent == "osascript",
           arguments.contains(where: Self.addressesTheRealApp) {
            let handler: (@Sendable ([String]) -> Void)? = blockedSpawnLock.withLock {
                blockedAppleScriptSpawns.append(arguments)
                return blockedSpawnHandler
            }
            let caller = Thread.callStackSymbols.dropFirst().prefix(20).joined(separator: "\n")
            FileHandle.standardError.write(Data(
                "TEST-SPAWN-BLOCKED osascript in a test process; inject a fake runtime. Caller:\n\(caller)\n".utf8))
            // The product target cannot link the test framework, so with no handler installed
            // the whole test run stops here: no test can reach the real Logic and still pass.
            guard let handler else {
                fatalError("A unit test tried to spawn osascript \(arguments.prefix(2)); inject a fake runtime.")
            }
            handler(arguments)
            return .spawnFailed("osascript is blocked in test processes")
        }
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        stdin.fileHandleForWriting.closeFile()

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        let maxBytes = max(0, outputLimitBytes)
        let stdoutBuffer = PipeDrainBuffer(maxBytes: maxBytes)
        let stderrBuffer = PipeDrainBuffer(maxBytes: maxBytes)
        let group = DispatchGroup()

        // #843: `availableData` raises an Objective-C `NSFileHandleOperationException` when the pipe
        // goes bad, and a Swift `catch` cannot see one. Inside a `readabilityHandler` that is worse
        // than a crash in a plain loop: the exception unwinds past `group.leave()`, so a process
        // that survived it would wait on this group forever. `read(upToCount:)` reports the same
        // condition as a Swift `Error`, and a failed read is treated exactly as end of file —
        // whatever was buffered is what the caller gets, and the group is always released.
        func drain(_ pipe: Pipe, into buffer: PipeDrainBuffer) {
            group.enter()
            pipe.fileHandleForReading.readabilityHandler = { fileHandle in
                let chunk = (try? fileHandle.read(upToCount: 64 * 1024)) ?? nil
                guard let chunk, !chunk.isEmpty else {
                    fileHandle.readabilityHandler = nil
                    group.leave()
                    return
                }
                buffer.append(chunk)
            }
        }
        drain(stdout, into: stdoutBuffer)
        drain(stderr, into: stderrBuffer)

        group.enter()
        process.terminationHandler = { _ in group.leave() }

        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            group.leave()
            group.leave()
            group.leave()
            return .spawnFailed(String(describing: error))
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            let pid = process.processIdentifier
            if process.isRunning {
                Log.warn(
                    "'\(executable)' exceeded \(timeout)s timeout (pid \(pid)); sending SIGTERM",
                    subsystem: "process"
                )
                process.terminate()
            }
            if group.wait(timeout: .now() + 0.2) == .timedOut, process.isRunning {
                Log.error(
                    "'\(executable)' (pid \(pid)) ignored SIGTERM after 0.2s; escalating to SIGKILL",
                    subsystem: "process"
                )
                kill(pid, SIGKILL)
                _ = group.wait(timeout: .now() + 0.5)
            }
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            return .timedOut
        }

        let stdoutSnapshot = stdoutBuffer.snapshot()
        let stderrSnapshot = stderrBuffer.snapshot()
        return .completed(
            Output(
                exitCode: process.terminationStatus,
                // Lenient decode: String(data:encoding:) returns nil when the
                // output-limit cut a multibyte sequence mid-scalar, nilling the
                // WHOLE buffer (dropped Korean/UTF-8 tails). String(decoding:as:)
                // substitutes U+FFFD for the truncated tail and keeps the valid
                // prefix. Valid UTF-8 is byte-identical.
                stdout: String(decoding: stdoutSnapshot.data, as: UTF8.self),
                stderr: String(decoding: stderrSnapshot.data, as: UTF8.self),
                stdoutTruncated: stdoutSnapshot.truncated,
                stderrTruncated: stderrSnapshot.truncated
            )
        )
    }

    private struct PipeDrainSnapshot {
        let data: Data
        let truncated: Bool
    }

    private final class PipeDrainBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private var data = Data()
        private var truncated = false

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func append(_ chunk: Data) {
            lock.lock()
            defer { lock.unlock() }

            let remaining = maxBytes - data.count
            if remaining > 0 {
                data.append(contentsOf: chunk.prefix(remaining))
            }
            if chunk.count > max(remaining, 0) {
                truncated = true
            }
        }

        func snapshot() -> PipeDrainSnapshot {
            lock.lock()
            defer { lock.unlock() }
            return PipeDrainSnapshot(data: data, truncated: truncated)
        }
    }
}
