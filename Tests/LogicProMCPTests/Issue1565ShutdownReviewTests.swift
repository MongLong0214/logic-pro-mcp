import Darwin
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1565 review round 1 (PR #1679): the disconnect shutdown must keep answering what it already
/// accepted (STDIO-003), must be the only teardown and wait for a held mutation (STDIO-002), and
/// must not depend on stderr being drained or open (STDIO-001). Every wait is a count of polls,
/// not a clock reading (#804), and every spawned process is killed on the way out.
@Suite("#1565 review: one bounded shutdown that finishes what it accepted", .serialized)
struct Issue1565ShutdownReviewTests {
    private static let executable = ProcessInfo.processInfo.environment[
        "LPMCP_TEST_DEBUG_SERVER_EXECUTABLE"
    ].map { URL(fileURLWithPath: $0) } ?? URL(
        fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true
    ).appendingPathComponent(".build/debug/LogicProMCP")

    private static var hasBinary: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    private static let initialize = Data((#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":"#
        + #"{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"issue1565","version":"0"}}}"#
        + "\n").utf8)

    /// Reads until `stop(collected)` or `polls` 200 ms polls pass, or EOF.
    private static func read(_ fd: Int32, polls: Int = 150, until stop: (Data) -> Bool) -> Data {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        for _ in 0..<polls where !stop(collected) {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            collected.append(contentsOf: buffer[0..<n])
        }
        return collected
    }

    private static func hasResult(_ data: Data) -> Bool {
        String(decoding: data, as: UTF8.self).contains(#""result""#)
    }

    /// 100 polls of 20 ms: at least 2 s.
    private static func gone(_ pid: pid_t, polls: Int = 100) -> Bool {
        for _ in 0..<polls {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    private static func exited(_ process: Process, polls: Int = 100) -> Bool {
        for _ in 0..<polls {
            if !process.isRunning { return true }
            usleep(20_000)
        }
        return !process.isRunning
    }

    /// Fills a pipe through its write end until not one more byte fits. O_NONBLOCK lives on the
    /// open file description the child shares, so it is set only for the fill and cleared before
    /// the test goes on: the server's own writes stay blocking, as they are in the field.
    private static func fill(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let chunk = [UInt8](repeating: UInt8(ascii: "x"), count: 4096)
        var size = chunk.count
        for _ in 0..<100_000 {
            let n = chunk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, size) }
            if n < 0 {
                guard errno == EAGAIN, size > 1 else { break }
                size /= 2
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
    }

    /// A stderr pipe whose write end this test keeps. `Process.run` closes the parent's copy of a
    /// `Pipe`'s write end, so the pipe is raw and the child gets a duplicate.
    private static func stderrPipe() -> (read: Int32, write: Int32, child: FileHandle) {
        var fds: [Int32] = [-1, -1]
        _ = pipe(&fds)
        return (fds[0], fds[1], FileHandle(fileDescriptor: dup(fds[1]), closeOnDealloc: true))
    }

    // MARK: STDIO-003

    @Test("stdin EOF after a 12-request batch: the whole reply is written, then exit 0",
          .enabled(if: hasBinary), arguments: [false, true])
    func batchReplySurvivesStdinEOF(afterEmptyBatch: Bool) throws {
        let process = Process()
        process.executableURL = Self.executable
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let out = stdout.fileHandleForReading.fileDescriptor
        stdin.fileHandleForWriting.write(Self.initialize)
        #expect(Self.hasResult(Self.read(out, until: Self.hasResult)), "no initialize reply")

        // `[]` first: the SDK answers it with an error that must not settle the batch's replies.
        if afterEmptyBatch { stdin.fileHandleForWriting.write(Data("[]\n".utf8)) }
        stdin.fileHandleForWriting.write(Self.batch)
        try stdin.fileHandleForWriting.close()
        usleep(1_200_000) // the reviewer's client started reading 1.2 s after closing stdin
        let reply = Self.read(out, polls: 300) { _ in false }

        #expect(reply.last == UInt8(ascii: "\n"), "the reply frame was cut: \(reply.count) bytes")
        let frame = reply.split(separator: UInt8(ascii: "\n")).last.map { Data($0) } ?? Data()
        let batchReply = try #require(
            (try? JSONSerialization.jsonObject(with: frame)) as? [[String: Any]],
            "\(reply.count) bytes; not a JSON batch reply")
        #expect(batchReply.count == 12)
        #expect(batchReply.allSatisfy { $0["result"] != nil })
        #expect(Self.exited(process))
        process.waitUntilExit()
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
    }

    private static let batch = Data(("[" + (2...13).map {
        #"{"jsonrpc":"2.0","id":\#($0),"method":"tools/list"}"#
    }.joined(separator: ",") + "]\n").utf8)

    private static func launch() throws -> (Process, Pipe, Pipe) {
        let process = Process()
        process.executableURL = executable
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        stdin.fileHandleForWriting.write(initialize)
        #expect(hasResult(read(stdout.fileHandleForReading.fileDescriptor, until: hasResult)), "no initialize reply")
        return (process, stdin, stdout)
    }

    // MARK: STDIO-005

    enum Cut: String, CaseIterable, Sendable { case stdoutClosed, sigterm }

    /// Stdin closes with a large batch reply owed and nobody reading stdout, so the reply drain is
    /// waiting (up to 10 s). A terminal event must end that wait: the exit comes within 150 polls
    /// of 20 ms, with status 1 because the reply was not written.
    @Test("a terminal event during an EOF reply drain ends it", .enabled(if: hasBinary), arguments: Cut.allCases)
    func terminalEventCutsTheReplyDrain(_ cut: Cut) throws {
        let (process, stdin, stdout) = try Self.launch()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        stdin.fileHandleForWriting.write(Self.batch)
        try stdin.fileHandleForWriting.close()
        usleep(300_000)
        #expect(process.isRunning, "no drain was under way to cut")
        switch cut {
        case .stdoutClosed: try stdout.fileHandleForReading.close()
        case .sigterm: kill(process.processIdentifier, SIGTERM)
        }
        #expect(Self.exited(process, polls: 150), "\(cut): the drain was not cut short")
        if !process.isRunning {
            process.waitUntilExit()
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 1)
        }
    }

    // MARK: STDIO-006

    /// SIGTERM right after initialize, while the startup poll is under way: teardown completes and
    /// the exit is 0, not the watchdog's 1. Bound: 250 polls of 20 ms, above the 1 s drain plus the
    /// 3 s cleanup grace only if cleanup really hangs.
    @Test("SIGTERM right after initialize finishes teardown and exits 0", .enabled(if: hasBinary))
    func sigtermAfterInitializeExitsCleanly() throws {
        let (process, stdin, _) = try Self.launch()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? stdin.fileHandleForWriting.close()
        }
        kill(process.processIdentifier, SIGTERM)
        #expect(Self.exited(process, polls: 250))
        if !process.isRunning {
            process.waitUntilExit()
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 0)
        }
    }

    // MARK: STDIO-001

    enum Cause: String, CaseIterable, Sendable { case stdinEOF, sighup, stdoutClosed, parentDied }

    @Test("a full stderr pipe does not hold the exit back", .enabled(if: hasBinary), arguments: Cause.allCases)
    func fullStderrDoesNotBlockShutdown(_ cause: Cause) throws {
        let stdin = Pipe(), stdout = Pipe(), stderr = Self.stderrPipe()
        let process = Process()
        if cause == .parentDied {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            // `<&0`: a non-interactive shell otherwise gives a background job /dev/null as stdin.
            process.arguments = ["-c", #""$0" <&0 & echo "pid=$!"; wait"#, Self.executable.path]
        } else {
            process.executableURL = Self.executable
        }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr.child
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? stdin.fileHandleForWriting.close()
            close(stderr.read)
            close(stderr.write)
        }
        let out = stdout.fileHandleForReading.fileDescriptor
        stdin.fileHandleForWriting.write(Self.initialize)
        let text = String(decoding: Self.read(out, until: Self.hasResult), as: UTF8.self)
        #expect(text.contains(#""result""#), "no initialize reply")
        let serverPID: pid_t
        if cause == .parentDied {
            let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("pid=") })
            serverPID = try #require(pid_t(line.dropFirst(4)))
        } else {
            serverPID = process.processIdentifier
        }
        defer { if kill(serverPID, 0) == 0 { kill(serverPID, SIGKILL) } }

        Self.fill(stderr.write)
        switch cause {
        case .stdinEOF: try stdin.fileHandleForWriting.close()
        case .sighup: kill(serverPID, SIGHUP)
        case .stdoutClosed:
            try stdout.fileHandleForReading.close()
            stdin.fileHandleForWriting.write(Data((#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"# + "\n").utf8))
        case .parentDied: kill(process.processIdentifier, SIGKILL)
        }
        #expect(Self.gone(serverPID), "\(cause): server still running with stderr full")
    }

    @Test("a closed stderr does not abort the shutdown", .enabled(if: hasBinary))
    func closedStderrStillExitsCleanly() throws {
        let stdin = Pipe(), stdout = Pipe(), stderr = Self.stderrPipe()
        let process = Process()
        process.executableURL = Self.executable
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr.child
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? stdin.fileHandleForWriting.close()
        }
        stdin.fileHandleForWriting.write(Self.initialize)
        #expect(Self.hasResult(Self.read(stdout.fileHandleForReading.fileDescriptor, until: Self.hasResult)))
        close(stderr.read)
        close(stderr.write)
        kill(process.processIdentifier, SIGHUP)
        #expect(Self.exited(process))
        process.waitUntilExit()
        #expect(process.terminationReason == .exit, "killed by signal \(process.terminationStatus)")
        #expect(process.terminationStatus == 0)
    }

    // MARK: STDIO-002

    private actor Events {
        var list: [String] = []
        func add(_ event: String) { list.append(event) }
    }

    private final class Exits: @unchecked Sendable {
        let lock = NSLock()
        var statuses: [Int32] = []
        func add(_ status: Int32) { lock.lock(); statuses.append(status); lock.unlock() }
        var snapshot: [Int32] { lock.lock(); defer { lock.unlock() }; return statuses }
    }

    /// The production `serve` path with a held mutation claim when stdin ends: nothing is stopped
    /// while the claim is held, and after its release teardown runs once, in order, then exit 0.
    @Test("stdin EOF with a held mutation: no teardown until release, then exactly one")
    func eofWaitsForAHeldMutationInTheProductionLifecycle() async throws {
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1]
        #expect(pipe(&input) == 0)
        #expect(pipe(&output) == 0)
        defer { for fd in [input[0], output[0], output[1]] { close(fd) } }

        let events = Events()
        let exits = Exits()
        let gate = LogicMutationGate()
        let ledger = ResponseLedger()
        let shutdownBox = ShutdownBox()
        let (inRead, outWrite) = (input[0], output[1])
        let overrides = LogicProServerRuntimeOverrides(
            cleanupStartupArtifacts: {},
            startPorts: {},
            registerChannels: {},
            startChannels: { .init(started: [], failures: [:], degraded: [:]) },
            startPoller: {},
            registerHandlers: {},
            serve: nil,
            stopPoller: { await events.add("stopPoller") },
            stopChannels: { await events.add("stopChannels") },
            stopPorts: { await events.add("stopPorts") },
            makeTransport: {
                SerializedStdioTransport(input: inRead, output: outWrite,
                                         onPeerGone: { shutdownBox.trigger($0) },
                                         responseLedger: ledger)
            }
        )
        let server = LogicProServer(runtimeOverrides: overrides, mutationGate: gate)
        let shutdown = DisconnectShutdown(
            inFlightMutation: { server.inFlightMutation() },
            pendingReplies: { ledger.pending },
            flushFailed: { ledger.flushFailed },
            stop: { await server.stop() },
            exitProcess: { exits.add($0) },
            log: { _ in }
        )
        shutdownBox.set(shutdown)
        ClientDisconnect.install { shutdown.trigger(reason: $0) }
        defer { ClientDisconnect.install(nil) }

        guard case let .acquired(claim) = gate.acquire(operation: "track.rename") else {
            Issue.record("could not take the mutation gate")
            return
        }
        let running = Task { try await server.start() }
        defer { running.cancel() }

        _ = Self.initialize.withUnsafeBytes { Darwin.write(input[1], $0.baseAddress, $0.count) }
        #expect(Self.hasResult(Self.read(output[0], until: Self.hasResult)), "no initialize reply")
        close(input[1]) // stdin EOF while the claim is held

        for _ in 0..<30 { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(await events.list.isEmpty, "teardown ran while a mutation held the gate")
        #expect(exits.snapshot.isEmpty)
        #expect(server.inFlightMutation() == "track.rename")

        gate.release(claim)
        for _ in 0..<200 where exits.snapshot.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(exits.snapshot == [0])
        #expect(await events.list == ["stopPoller", "stopChannels", "stopPorts"])
    }

    private final class ShutdownBox: @unchecked Sendable {
        let lock = NSLock()
        var shutdown: DisconnectShutdown?
        func set(_ value: DisconnectShutdown) { lock.lock(); shutdown = value; lock.unlock() }
        func trigger(_ reason: String) { lock.lock(); let s = shutdown; lock.unlock(); s?.trigger(reason: reason) }
    }
}
