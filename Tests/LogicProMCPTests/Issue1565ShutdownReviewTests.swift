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
    private static func read(_ fd: Int32, polls: Int = 150, stall: (() -> Void)? = nil,
                             until stop: (Data) -> Bool) -> Data {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        for index in 0..<polls where !stop(collected) {
            if index == 50, let stall { stall() } // 10 s without the reply
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            collected.append(contentsOf: buffer[0..<n])
        }
        return collected
    }


    // #1911: when a spawned server has not answered initialize within 10 s, record where it is
    // blocked. Nothing runs and nothing is written unless that happens. In CI the report lands in
    // the uploaded shard artifact (`$RUNNER_TEMP/test-shard-results/stall-diag`).
    static func diagDir() -> String {
        let base = ProcessInfo.processInfo.environment["RUNNER_TEMP"].map { $0 + "/test-shard-results" }
            ?? NSTemporaryDirectory()
        let dir = base + "/stall-diag"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The spawned server's stderr, kept in the private temp dir so it is read only on a stall.
    static func serverStderr(_ label: String) -> (handle: FileHandle, path: String) {
        let path = NSTemporaryDirectory() + "issue1565-\(label)-\(UUID().uuidString).stderr"
        FileManager.default.createFile(atPath: path, contents: nil)
        return (FileHandle(forWritingAtPath: path) ?? FileHandle.nullDevice, path)
    }

    static func shell(_ command: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command + " 2>&1"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "could not run \(command)\n" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// ps, lsof of the server and of this test process, a 5 s `sample` of the server, and what the
    /// server wrote to stderr so far (from `stderrPath`, or non-blocking from `stderrFD`).
    static func diagnoseStall(_ label: String, pid: pid_t?, stderrPath: String? = nil, stderrFD: Int32? = nil) {
        let dir = diagDir()
        let me = getpid()
        var report = "=== INIT STALL \(label) server=\(pid.map(String.init) ?? "?") test=\(me) at \(Date())\n"
        if let pid {
            let sampleFile = dir + "/sample-\(label)-\(pid).txt"
            report += shell("ps -o pid,ppid,stat,wchan,etime,command -p \(pid); ps -o pid,ppid,stat,wchan,etime,command -g $(ps -o pgid= -p \(pid))")
            report += "--- lsof server\n" + shell("lsof -nP -p \(pid)")
            _ = shell("sample \(pid) 5 -file \(sampleFile)")
            report += "--- sample\n" + ((try? String(contentsOfFile: sampleFile, encoding: .utf8)) ?? "no sample\n")
        }
        report += "--- lsof test process\n" + shell("lsof -nP -p \(me)")
        report += "--- children of test\n" + shell("ps -axo pid,ppid,stat,etime,command | awk '$2==\(me)'")
        if let stderrPath {
            report += "--- server stderr so far\n" + ((try? String(contentsOfFile: stderrPath, encoding: .utf8)) ?? "(unreadable)\n")
        } else if let stderrFD {
            let flags = fcntl(stderrFD, F_GETFL)
            _ = fcntl(stderrFD, F_SETFL, flags | O_NONBLOCK)
            var buffer = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(stderrFD, &buffer, buffer.count)
            _ = fcntl(stderrFD, F_SETFL, flags)
            report += "--- server stderr so far\n" + (n > 0 ? String(decoding: buffer[0..<n], as: UTF8.self) : "(none, n=\(n))\n")
        }
        let path = dir + "/stall-\(label)-\(pid ?? 0)-\(me).txt"
        try? report.write(toFile: path, atomically: true, encoding: .utf8)
        print("initialize stall in \(label): diagnostics at \(path)")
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
        let batchStderr = Self.serverStderr("batch")
        process.standardError = batchStderr.handle
        // Read only by diagnoseStall, which copies it into its report; never left behind.
        defer { try? batchStderr.handle.close(); try? FileManager.default.removeItem(atPath: batchStderr.path) }
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let out = stdout.fileHandleForReading.fileDescriptor
        stdin.fileHandleForWriting.write(Self.initialize)
        let batchPID = process.processIdentifier
        #expect(Self.hasResult(Self.read(out, stall: { Self.diagnoseStall("batch", pid: batchPID, stderrPath: batchStderr.path) }, until: Self.hasResult)), "no initialize reply")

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
        let launchStderr = serverStderr("launch")
        process.standardError = launchStderr.handle
        // Read only by diagnoseStall, which copies it into its report; never left behind.
        defer { try? launchStderr.handle.close(); try? FileManager.default.removeItem(atPath: launchStderr.path) }
        try process.run()
        stdin.fileHandleForWriting.write(initialize)
        let launchPID = process.processIdentifier
        #expect(hasResult(read(stdout.fileHandleForReading.fileDescriptor, stall: { diagnoseStall("launch", pid: launchPID, stderrPath: launchStderr.path) }, until: hasResult)), "no initialize reply")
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

    /// A spawned server's end and everything it logged. `ready` waits until the bring-up is over before the signal.
    private static func exitOfASpawnedServer(_ signal: Int32, ready: Bool) throws -> (status: Int32, log: String) {
        let process = Process()
        let stdin = Pipe(), stdout = Pipe(), stderr = serverStderr("signal-\(signal)")
        process.executableURL = executable
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr.handle
        process.environment = ProcessInfo.processInfo.environment.merging(["LOG_LEVEL": "info"]) { _, new in new }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? stdin.fileHandleForWriting.close()
            try? stderr.handle.close()
            try? FileManager.default.removeItem(atPath: stderr.path)
        }
        func log() throws -> String { try String(contentsOfFile: stderr.path, encoding: .utf8) }
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: initialize)
        let reply = read(stdout.fileHandleForReading.fileDescriptor) { $0.contains(10) }
        try #require(hasResult(reply) && reply.contains(10))
        if ready {
            stdin.fileHandleForWriting.write(Issue1565ClientDisconnectTests.demand)
            _ = read(stdout.fileHandleForReading.fileDescriptor, until: hasResult)
            for _ in 0..<1500 where try !log().contains("StatePoller started") { usleep(20_000) }
            let up = try log()
            try #require(up.contains("StatePoller started"), "the bring-up never ended: \(up)")
        }
        try #require(kill(process.processIdentifier, signal) == 0)
        let polls = Int((DisconnectShutdown.drainSeconds + DisconnectShutdown.stopSeconds) * 50) + 50
        let ended = exited(process, polls: polls)
        let written = try log()
        try #require(ended, "shutdown timed out: \(written)")
        process.waitUntilExit()
        try #require(process.terminationReason == .exit, "\(written)")
        #expect(written.contains("Client disconnected (\(signal == SIGHUP ? "SIGHUP" : "SIGTERM"))"), "\(written)")
        return (process.terminationStatus, written)
    }

    /// Status 1 is right in one case only: the server's own log shows that it was still creating the MIDI client, which
    /// cannot be stopped half way, when the stop limit ran out (CEO 2026-12-25). A teardown that hangs after the client
    /// was created or refused, any other cause and a missing log are failures.
    static func earlyExitIsRight(_ status: Int32, log: String) -> Bool {
        switch status {
        case 0:
            return log.contains("Disconnect shutdown: clean, exit 0")
        case 1:
            return log.contains("Disconnect shutdown: stop watchdog, exit 1")
                && log.contains("MIDIPortManager: creating the MIDI client")
                && !log.contains("MIDIPortManager started") && !log.contains("MIDI port manager unavailable")
        default:
            return false
        }
    }

    @Test("status 1 counts only with proof of an unfinished MIDI client", arguments: [
        (0, "Disconnect shutdown: clean, exit 0", true), (0, "", false),
        (1, "MIDIPortManager: creating the MIDI client\nDisconnect shutdown: stop watchdog, exit 1", true),
        (1, "MIDIPortManager: creating the MIDI client\nMIDIPortManager started (client: 1)\nDisconnect shutdown: stop watchdog, exit 1", false),
        (1, "MIDIPortManager: creating the MIDI client\nMIDI port manager unavailable\nDisconnect shutdown: stop watchdog, exit 1", false),
        (1, "MIDIPortManager: creating the MIDI client\nDisconnect shutdown: drain watchdog, exit 1", false),
        (1, "MIDIPortManager: creating the MIDI client\nDisconnect shutdown: reply failure, exit 1", false),
        (1, "Disconnect shutdown: stop watchdog, exit 1", false), (1, "", false), (2, "Disconnect shutdown: clean, exit 0", false),
    ])
    func earlyExitNeedsProof(_ row: (status: Int, log: String, right: Bool)) {
        let right = Self.earlyExitIsRight(Int32(row.status), log: row.log)
        if row.right { #expect(right, "\(row)") } else { #expect(!right, "\(row)") }
    }

    /// The bring-up is over: nothing excuses another status than 0.
    @Test("a signal once the server is up finishes teardown and exits 0", .enabled(if: hasBinary), arguments: [SIGTERM, SIGHUP])
    func signalAfterStartupExitsCleanly(_ signal: Int32) throws {
        let end = try Self.exitOfASpawnedServer(signal, ready: true)
        #expect(end.status == 0, "\(end.log)")
        #expect(end.log.contains("Disconnect shutdown: clean, exit 0"), "\(end.log)")
    }

    @Test("a signal after initialize exits cleanly without creating a MIDI client",
          .enabled(if: hasBinary), arguments: [SIGTERM, SIGHUP])
    func signalDuringStartup(_ signal: Int32) throws {
        let end = try Self.exitOfASpawnedServer(signal, ready: false)
        #expect(end.status == 0, "\(end.log)")
        #expect(!end.log.contains("MIDIPortManager: creating the MIDI client"))
        #expect(!end.log.contains("StatePoller started"))
    }

    private struct ToolReply: Encodable {
        let jsonrpc = "2.0"
        let id = 7
        let result: CallTool.Result
    }

    @Test("only a client that is gone ends the bring-up; one that closed stdin still gets its answer",
          arguments: [("stdin_eof", false), ("SIGHUP", true), ("SIGTERM", true), ("stdout_closed", true), ("parent_exited", true)])
    func startupClosesOnlyForAClientThatIsGone(_ row: (reason: String, closes: Bool)) async throws {
        let startup = StartupReadiness(), exited = StartupReadiness()
        let shutdown = DisconnectShutdown(
            inFlightMutation: { nil }, closeStartup: { startup.close() }, stop: {},
            exitProcess: { _ in exited.markReady() }, log: { _ in })
        let cleanup = shutdown.trigger(reason: row.reason)
        if row.closes { #expect(startup.isClosed, "\(row.reason)") } else { #expect(!startup.isClosed, "\(row.reason)") }
        await cleanup?.value
        try #require(await exited.wait(timeout: 10) == .ready)
    }

    enum Pause: CaseIterable, Sendable { case beforePorts, creatingClient, registering, afterChannels }

    @Test("disconnect during startup drains the refusal and only a blocked port stop exits 1",
          arguments: Pause.allCases)
    func disconnectDuringStartup(_ pause: Pause) async throws {
        let reached = StartupReadiness(), resume = StartupReadiness(), stopped = StartupReadiness()
        let releaseClient = DispatchSemaphore(value: 0)
        defer { releaseClient.signal(); resume.markReady() }
        let events = Events(), exits = Exits(), disposed = StartupReadiness()
        // Hold the actual port actor's serial executor, not a reentrant async sleep.
        let ports = MIDIPortManager(runtime: .init(
            createClient: { _, client in
                if pause == .creatingClient {
                    reached.markReady()
                    if releaseClient.wait(timeout: .now() + 10) == .timedOut { return -1 }
                }
                client = 42
                return 0
            },
            createSource: { _, _, _ in -1 }, createDestination: { _, _, _, _ in -1 },
            disposeEndpoint: { _ in -1 }, disposeClient: { _ in disposed.markReady(); return 0 },
            endpointRuntime: .production
        ))
        @Sendable func pauseAt(_ point: Pause) async {
            guard pause == point else { return }
            reached.markReady()
            _ = await resume.wait(timeout: 10)
        }
        let overrides = LogicProServerRuntimeOverrides(
            startPorts: { await events.add("ports"); try await ports.start() },
            registerChannels: { await pauseAt(.registering) },
            startChannels: {
                await events.add("channels")
                await pauseAt(.afterChannels)
                return .init(started: [.osc], failures: [:], degraded: [:])
            },
            startPoller: { await events.add("poller") },
            stopPoller: { await events.add("stopPoller") },
            stopChannels: { await events.add("stopChannels") },
            stopPorts: { await events.add("stopPorts"); await ports.stop() }
        )
        let server = LogicProServer(runtimeOverrides: overrides, pollerRuntime: .fastTest)
        let plan = await server.runtimePlan()
        plan.readiness.arm {
            await pauseAt(.beforePorts)
            await plan.bringUp()
        }
        let startup = Task { _ = await plan.readiness.wait(timeout: 5) }
        try #require(await reached.wait(timeout: 3) == .ready)
        let ledger = ResponseLedger(), output = Pipe()
        let transport = SerializedStdioTransport(output: output.fileHandleForWriting.fileDescriptor,
                                                 responseLedger: ledger)
        ledger.accepted(Data(#"{"jsonrpc":"2.0","method":"tools/call","id":7}"#.utf8))
        let reply = Task {
            let result = await LogicProServer.startupNotReadyResult(
                tool: "logic_transport", readiness: plan.readiness, timeout: 5)
            let refusal = try #require(result)
            let isError = try #require(refusal.isError)
            #expect(isError)
            try await transport.send(JSONEncoder().encode(ToolReply(result: refusal)))
        }
        let exited = StartupReadiness()
        let shutdown = DisconnectShutdown(
            drainSeconds: 0.5, stopSeconds: 0.25,
            inFlightMutation: { server.inFlightMutation() }, pendingReplies: { ledger.pending },
            flushFailed: { ledger.flushFailed }, closeStartup: { server.closeStartup() },
            stop: { await server.stop(); stopped.markReady() },
            exitProcess: { status in
                #expect(ledger.pending == 0)
                exits.add(status)
                exited.markReady()
            },
            log: { _ in }
        )
        let cleanup = try #require(shutdown.trigger(reason: "SIGHUP"))
        shutdown.trigger(reason: "SIGTERM")
        // The limits above decide when it ends; this only keeps a slow runner from failing the wait itself.
        try #require(await exited.wait(timeout: 10) == .ready)
        let expected: [Int32] = pause == .creatingClient ? [1] : [0]
        #expect(exits.snapshot == expected)
        try await reply.value
        let frame = Self.read(output.fileHandleForReading.fileDescriptor, polls: 2) { $0.contains(10) }
        #expect(ResponseLedger.replyIDs(in: frame) == ["n:7"])
        #expect(String(decoding: frame, as: UTF8.self).contains("server is shutting down"))
        let beforeRelease = await events.list
        #expect(Array(beforeRelease.suffix(3)) == ["stopPoller", "stopChannels", "stopPorts"])
        #expect(stopped.current == (pause == .creatingClient ? .pending : .ready))
        if pause == .creatingClient { #expect(disposed.current == .pending) }
        releaseClient.signal()
        resume.markReady()
        await startup.value
        await plan.readiness.disarm()?.value
        try #require(await stopped.wait(timeout: 2) == .ready)
        await cleanup.value // Include the normal exit attempt after the watchdog won.
        let history = await events.list
        let starts = history.filter { !$0.hasPrefix("stop") }
        let expectedStarts = pause == .beforePorts ? [] : (pause == .afterChannels ? ["ports", "channels"] : ["ports"])
        #expect(starts == expectedStarts)
        #expect(Array(history.prefix(expectedStarts.count)) == expectedStarts)
        if pause == .afterChannels {
            #expect(Array(history.suffix(2)) == ["stopChannels", "stopPorts"])
        }
        #expect(disposed.current == (pause == .beforePorts ? .pending : .ready))
        #expect(exits.snapshot == expected)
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
        let text = String(decoding: Self.read(out, stall: {
            let shPID = process.processIdentifier
            let child = Self.shell("pgrep -P \(shPID)").split(separator: "\n").first.flatMap { pid_t($0) }
            Self.diagnoseStall("fullstderr-\(cause)", pid: cause == .parentDied ? child : shPID, stderrFD: stderr.read)
        }, until: Self.hasResult), as: UTF8.self)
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
        // stderr is closed below, so the server's log goes to a file too: on failure it shows the
        // shutdown path that set the status.
        let logFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("closed-stderr-\(UUID().uuidString).log").path
        process.environment = ProcessInfo.processInfo.environment
            .merging(["LOG_FILE": logFile, "LOG_LEVEL": "debug"]) { _, new in new }
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? stdin.fileHandleForWriting.close()
            try? FileManager.default.removeItem(atPath: logFile)
        }
        stdin.fileHandleForWriting.write(Self.initialize)
        let closedPID = process.processIdentifier
        #expect(Self.hasResult(Self.read(stdout.fileHandleForReading.fileDescriptor,
            stall: { Self.diagnoseStall("closedstderr", pid: closedPID, stderrFD: stderr.read) }, until: Self.hasResult)))
        stdin.fileHandleForWriting.write(Issue1565ClientDisconnectTests.demand)
        _ = Self.read(stdout.fileHandleForReading.fileDescriptor, until: Self.hasResult)
        // The MIDI ports open on demand and cannot be stopped half way. On a slow Mac that
        // outlasted the 3 s stop limit (CI 2026-12-25: SIGHUP 4 ms after the start, exit 1), so wait for it.
        for _ in 0..<1500 where (try? String(contentsOfFile: logFile, encoding: .utf8))?.contains("StatePoller started") != true {
            usleep(20_000)
        }
        close(stderr.read)
        close(stderr.write)
        kill(process.processIdentifier, SIGHUP)
        #expect(Self.exited(process))
        process.waitUntilExit()
        #expect(process.terminationReason == .exit, "killed by signal \(process.terminationStatus)")
        #expect(process.terminationStatus == 0,
                "server log:\n\((try? String(contentsOfFile: logFile, encoding: .utf8)) ?? "<none>")")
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
        let server = LogicProServer(runtimeOverrides: overrides, pollerRuntime: .fastTest, mutationGate: gate)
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
        _ = await server.startupReadiness.wait(timeout: 5)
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
