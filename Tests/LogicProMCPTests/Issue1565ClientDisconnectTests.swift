import Darwin
import Foundation
import Testing
@testable import LogicProMCP

/// #1565: a stdio server whose client is gone must exit, not live on polling Logic.
///
/// The binary tests spawn the built debug server (the way an MCP client does), send `initialize` and a tool call,
/// wait until its bring-up is over, then take the client away in one of three ways and require an exit with
/// status 0 within 2s. A client that leaves during the bring-up is Issue1565ShutdownReviewTests' case.
/// Every wait is bounded and every spawned process is killed on the way out. The bound is a count of
/// 20 ms polls, not a clock reading (#804): load only makes such a wait longer, never shorter.
@Suite("#1565 server exits when its client disconnects", .serialized)
struct Issue1565ClientDisconnectTests {
    /// 100 polls of 20 ms: at least 2 s.
    static let polls = 100

    private static let executable = ProcessInfo.processInfo.environment[
        "LPMCP_TEST_DEBUG_SERVER_EXECUTABLE"
    ].map { URL(fileURLWithPath: $0) } ?? URL(
        fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true
    ).appendingPathComponent(".build/debug/LogicProMCP")

    private static var hasBinary: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    private static let initialize = Data((#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":"#
        + #"{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"issue1565","version":"0"}}}"#
        + "\n").utf8)

    static let demand = Data((#"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n"
        + #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"logic_system","arguments":{"command":"help"}}}"#
        + "\n").utf8)

    @Test("an idle client coexists with a reservation and retries in the same session", .enabled(if: hasBinary))
    func lazyServerReservation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ProcessInfo.processInfo.environment.merging(
            ["TMPDIR": directory.path + "/", "LOG_LEVEL": "info"]) { _, new in new }
        let server = Process(), holder = Process()
        let input = Pipe(), output = Pipe(), commands = Pipe(), signals = Pipe()
        server.executableURL = Self.executable
        server.standardInput = input
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        server.environment = environment
        try server.run()
        defer {
            for child in [holder, server] where child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
        func line(_ pipe: Pipe) throws -> Data {
            let fd = pipe.fileHandleForReading.fileDescriptor
            var data = Data(), bytes = [UInt8](repeating: 0, count: 65536)
            for _ in 0..<250 {
                var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&item, 1, 200) > 0 else { continue }
                let count = read(fd, &bytes, bytes.count)
                if count <= 0 { break }
                data.append(contentsOf: bytes.prefix(count))
                if data.contains(10) { return data }
            }
            throw CocoaError(.fileReadUnknown)
        }
        func request(_ data: Data) throws -> [String: Any] {
            try input.fileHandleForWriting.write(contentsOf: data)
            let message = try JSONSerialization.jsonObject(with: line(output)) as? [String: Any]
            return try #require(message?["result"] as? [String: Any])
        }
        _ = try request(Self.initialize)
        let list = try request(Data((#"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n"
            + #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"# + "\n").utf8))
        #expect(list["tools"] != nil)
        for name in ["MIDI", "MCU", "KeyCmd", "Scripter"] {
            let census = VirtualMIDIEndpointRuntime.production.census(named: "LogicProMCP-\(name)-Internal")
            #expect(census.endpointCount == 0)
        }

        // A sibling, not the test parent, must own LOCK_EX. Only the server
        // under test participates in this census, even on a shared CI host.
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = ["-B", "-u", "-c", """
            import sys
            from Scripts.verify.live import exclusive
            rows = [dict(pid=int(sys.argv[1]), comm="LogicProMCP")]
            assert not exclusive.competing(rows)
            with exclusive.reserve_logic():
                print("reserved")
                input()
            print("released")
            input()
            try:
                with exclusive.reserve_logic():
                    raise AssertionError("no shared lock after first use")
            except BlockingIOError:
                assert exclusive.competing(rows)
                print("shared")
            """, String(server.processIdentifier)]
        holder.environment = environment
        holder.standardInput = commands
        holder.standardOutput = signals
        try holder.run()
        try #require(try line(signals) == Data("reserved\n".utf8))
        func help(_ id: Int) throws -> [String: Any] {
            try request(Data((#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"logic_system","arguments":{"command":"help"}}}"#
                + "\n").utf8))
        }
        let refusal = try help(3)
        let content = try #require(refusal["content"] as? [[String: Any]])
        let text = try #require(content.first?["text"] as? String)
        let body = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(body["state"] as? String == "C")
        #expect(text.contains("Another program has reserved Logic"))
        let attempted = try #require(body["write_attempted"] as? Bool)
        let retry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!attempted && retry)
        try commands.fileHandleForWriting.write(contentsOf: Data([10]))
        try #require(try line(signals) == Data("released\n".utf8))
        let success = try help(4)
        let helpContent = try #require(success["content"] as? [[String: Any]])
        let helpText = try #require(helpContent.first?["text"] as? String)
        #expect(helpText.contains("Logic Pro MCP"))
        #expect(!(success["isError"] as? Bool ?? false))
        try commands.fileHandleForWriting.write(contentsOf: Data([10]))
        #expect(try line(signals) == Data("shared\n".utf8))
        try input.fileHandleForWriting.close()
        #expect(Self.hasExited(server, polls: 300))
    }

    /// Reads `fd` until a line containing `"result"` arrives or `polls` 200 ms polls pass.
    private static func readUntilResult(_ fd: Int32, polls: Int = 150) -> String {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        for _ in 0..<polls where !String(decoding: collected, as: UTF8.self).contains(#""result""#) {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            collected.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: collected, as: UTF8.self)
    }

    /// Whether `pid` is gone within `polls` 20 ms polls. Works for a non-child: a reparented
    /// process is reaped by launchd, after which `kill(pid, 0)` fails with ESRCH.
    private static func isGone(_ pid: pid_t, polls: Int = polls) -> Bool {
        for _ in 0..<polls {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            usleep(20_000)
        }
        return false
    }

    private static func hasExited(_ process: Process, polls: Int = polls) -> Bool {
        for _ in 0..<polls {
            if !process.isRunning { return true }
            usleep(20_000)
        }
        return !process.isRunning
    }

    /// Creating the MIDI client cannot be stopped half way and takes seconds on a slow Mac (CI 2026-12-25).
    private static func waitUntilUp(_ log: String) throws {
        func text() -> String { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" }
        for _ in 0..<1500 where !text().contains("StatePoller started") { usleep(20_000) }
        let up = text()
        try #require(up.contains("StatePoller started"), "the bring-up never ended: \(up)")
    }

    private static func launchServer() throws -> (Process, Pipe, Pipe) {
        let process = Process()
        process.executableURL = executable
        let stdin = Pipe(), stdout = Pipe(), stderr = Issue1565ShutdownReviewTests.serverStderr("disconnect")
        defer { try? stderr.handle.close(); try? FileManager.default.removeItem(atPath: stderr.path) }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr.handle
        process.environment = ProcessInfo.processInfo.environment.merging(["LOG_LEVEL": "info"]) { _, new in new }
        try process.run()
        stdin.fileHandleForWriting.write(initialize)
        let reply = readUntilResult(stdout.fileHandleForReading.fileDescriptor)
        do {
            try #require(reply.contains(#""result""#), "the server never answered initialize")
            stdin.fileHandleForWriting.write(demand)
            _ = readUntilResult(stdout.fileHandleForReading.fileDescriptor)
            try waitUntilUp(stderr.path)
        } catch {
            kill(process.processIdentifier, SIGKILL)
            throw error
        }
        return (process, stdin, stdout)
    }

    @Test("stdin EOF: the server exits with status 0 within 2s", .enabled(if: hasBinary))
    func exitsOnStdinEOF() throws {
        let (process, stdin, _) = try Self.launchServer()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        try stdin.fileHandleForWriting.close()
        let exited = Self.hasExited(process)
        #expect(exited, "still running after \(Self.polls) polls of 20 ms after stdin EOF")
        if exited {
            process.waitUntilExit()
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 0)
        }
    }

    @Test("SIGHUP: the server exits with status 0 within 2s", .enabled(if: hasBinary))
    func exitsCleanlyOnSIGHUP() throws {
        let (process, stdin, _) = try Self.launchServer()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? stdin.fileHandleForWriting.close()
        }
        kill(process.processIdentifier, SIGHUP)
        let exited = Self.hasExited(process)
        #expect(exited, "still running after \(Self.polls) polls of 20 ms after SIGHUP")
        if exited {
            process.waitUntilExit()
            // Before the fix SIGHUP's default disposition killed the process: no cleanup, a signal
            // status. A clean exit is the point.
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 0)
        }
    }

    /// The client dies but another process still holds the write end of the server's stdin, so no EOF
    /// ever arrives. Here that other holder is this test; in the field it is whatever inherited the
    /// client's pipe. The parent is a shell that starts the server in the background, and SIGKILL on
    /// the shell is the client crashing.
    @Test("parent killed while stdin stays open: the server exits within 2s", .enabled(if: hasBinary))
    func exitsWhenParentDiesWithoutEOF() throws {
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `<&0` on purpose: a non-interactive shell otherwise gives a background job /dev/null as stdin.
        let stderr = Issue1565ShutdownReviewTests.serverStderr("orphan")
        defer { try? stderr.handle.close(); try? FileManager.default.removeItem(atPath: stderr.path) }
        parent.arguments = ["-c", #""$0" <&0 2>"$1" & echo "pid=$!"; wait"#, Self.executable.path, stderr.path]
        parent.environment = ProcessInfo.processInfo.environment.merging(["LOG_LEVEL": "info"]) { _, new in new }
        let stdin = Pipe(), stdout = Pipe()
        parent.standardInput = stdin
        parent.standardOutput = stdout
        parent.standardError = FileHandle.nullDevice
        try parent.run()
        defer {
            if parent.isRunning { kill(parent.processIdentifier, SIGKILL) }
            try? stdin.fileHandleForWriting.close()
        }
        stdin.fileHandleForWriting.write(Self.initialize)
        let text = Self.readUntilResult(stdout.fileHandleForReading.fileDescriptor)
        let pidLine = try #require(text.split(separator: "\n").first { $0.hasPrefix("pid=") })
        let serverPID = try #require(pid_t(pidLine.dropFirst(4)))
        defer { if kill(serverPID, 0) == 0 { kill(serverPID, SIGKILL) } }
        #expect(text.contains(#""result""#), "the server never answered initialize")
        stdin.fileHandleForWriting.write(Self.demand)
        _ = Self.readUntilResult(stdout.fileHandleForReading.fileDescriptor)
        try Self.waitUntilUp(stderr.path)

        kill(parent.processIdentifier, SIGKILL)
        parent.waitUntilExit()
        #expect(Self.isGone(serverPID), "server \(serverPID) still running \(Self.polls) polls after its parent died")
    }

    // MARK: - The shutdown itself, without a process

    private final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var events: [String] = []
        func add(_ event: String) { lock.lock(); events.append(event); lock.unlock() }
        var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return events }
    }

    private static func waitFor(_ recorder: Recorder, _ event: String) async -> Bool {
        for _ in 0..<200 {
            if recorder.snapshot.contains(event) { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return recorder.snapshot.contains(event)
    }

    /// Answers "track.rename" for the first `busyReads` reads, then nil.
    private final class InFlight: @unchecked Sendable {
        let lock = NSLock()
        var reads = 0
        let busyReads: Int
        init(busyReads: Int) { self.busyReads = busyReads }
        func read() -> String? { lock.lock(); defer { lock.unlock() }; reads += 1; return reads <= busyReads ? "track.rename" : nil }
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return reads > busyReads }
    }

    @Test("an in-flight write finishes before teardown; exit is 0 and happens once")
    func drainsInFlightWriteBeforeStopping() async {
        let recorder = Recorder()
        let write = InFlight(busyReads: 5)
        let shutdown = DisconnectShutdown(
            inFlightMutation: { write.read() },
            stop: { recorder.add("stop@\(write.finished ? "after" : "before")") },
            exitProcess: { recorder.add("exit(\($0))") },
            log: { _ in }
        )
        shutdown.trigger(reason: "stdin_eof")
        shutdown.trigger(reason: "SIGHUP")
        #expect(await Self.waitFor(recorder, "exit(0)"))
        #expect(recorder.snapshot == ["stop@after", "exit(0)"])
    }

    @Test("a write that never finishes is abandoned at the drain limit and the exit stays bounded")
    func abandonsAWriteThatNeverFinishes() async {
        let recorder = Recorder()
        let shutdown = DisconnectShutdown(
            drainSeconds: 0.2,
            inFlightMutation: { "track.rename" },
            stop: { recorder.add("stop") },
            exitProcess: { recorder.add("exit(\($0))") },
            log: { if $0.contains("abandoning track.rename") { recorder.add("abandoned") } }
        )
        shutdown.trigger(reason: "parent_exited")
        #expect(await Self.waitFor(recorder, "exit(0)"))
        #expect(recorder.snapshot == ["abandoned", "stop", "exit(0)"])
    }

    @Test("a teardown that hangs is cut off at the total bound with status 1")
    func hungTeardownStillExits() async {
        let recorder = Recorder()
        let shutdown = DisconnectShutdown(
            drainSeconds: 0.1, stopSeconds: 0.3,
            inFlightMutation: { nil },
            stop: { try? await Task.sleep(nanoseconds: 5_000_000_000) },
            exitProcess: { recorder.add("exit(\($0))") },
            log: { _ in }
        )
        shutdown.trigger(reason: "SIGHUP")
        #expect(await Self.waitFor(recorder, "exit(1)"))
    }

    @Test(arguments: ["logic_mixer.set_input_bus_verified", "logic_mixer.ensure_aux_bus_verified",
                      "logic_mixer.remove_aux_bus_verified", "track.rename"])
    func eofAllowsCheckedRoutingReadback(operation: String) {
        let shutdown = DisconnectShutdown(inFlightMutation: { operation }, pendingReplies: { 1 },
            stop: {}, exitProcess: { _ in }, log: { _ in })
        #expect(shutdown.drainLimit(for: "stdin_eof") == (operation == "track.rename" ? 10 : 30))
        #expect(shutdown.drainLimit(for: "stdout_closed") == 1)
        #expect(shutdown.drainLimit(for: "SIGHUP") == 1)
    }

    @Test("stdin EOF waits for owed replies; a reply that could not be written exits 1")
    func eofWaitsForOwedRepliesAndReportsAFailedFlush() async {
        let recorder = Recorder()
        let owed = InFlight(busyReads: 5)
        let shutdown = DisconnectShutdown(
            inFlightMutation: { nil },
            pendingReplies: { owed.read() == nil ? 0 : 1 },
            flushFailed: { true },
            stop: { recorder.add("stop@\(owed.finished ? "after" : "before")") },
            exitProcess: { recorder.add("exit(\($0))") },
            log: { _ in }
        )
        shutdown.trigger(reason: "stdin_eof")
        #expect(await Self.waitFor(recorder, "exit(1)"))
        #expect(recorder.snapshot == ["stop@after", "exit(1)"])
    }

    @Test("the ledger counts replies per request id, not per frame or notification")
    func ledgerCountsRequestsAndReplies() {
        let ledger = ResponseLedger()
        ledger.accepted(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
        ledger.accepted(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        ledger.accepted(Data(#"[{"jsonrpc":"2.0","id":2,"method":"tools/list"},{"jsonrpc":"2.0","id":"x","method":"tools/list"}]"#.utf8))
        ledger.accepted(Data("not json".utf8))
        #expect(ledger.pending == 3)
        ledger.wrote(Data(#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{}}"#.utf8))
        #expect(ledger.pending == 3)
        ledger.wrote(Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
        #expect(ledger.pending == 2)
        // A reply naming an id nobody asked for settles nothing.
        ledger.wrote(Data(#"{"jsonrpc":"2.0","id":"unrelated","error":{"code":-32600,"message":"x"}}"#.utf8))
        #expect(ledger.pending == 2)
        ledger.wrote(Data(#"[{"jsonrpc":"2.0","id":2,"result":{}},{"jsonrpc":"2.0","id":"x","result":{}}]"#.utf8))
        #expect(ledger.pending == 0)
        #expect(!ledger.flushFailed)
    }

    @Test("an error reply to `[]` cannot settle the valid batch that follows it")
    func emptyBatchErrorDoesNotSettleTheNextBatch() {
        let ledger = ResponseLedger()
        ledger.accepted(Data("[]".utf8))
        ledger.accepted(Data(#"[{"jsonrpc":"2.0","id":2,"method":"tools/list"},{"jsonrpc":"2.0","id":3,"method":"tools/list"}]"#.utf8))
        #expect(ledger.pending == 2)
        ledger.wrote(Data(#"{"jsonrpc":"2.0","id":"8F1D","error":{"code":-32600,"message":"Invalid Request"}}"#.utf8))
        ledger.wrote(Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}"#.utf8))
        #expect(ledger.pending == 2)
    }

    @Test("a reply still owed when the drain ends exits 1, never 0")
    func owedReplyAtDrainEndExitsOne() async {
        let recorder = Recorder()
        let shutdown = DisconnectShutdown(
            replyDrainSeconds: 0.1,
            inFlightMutation: { nil },
            pendingReplies: { 1 },
            stop: { recorder.add("stop") },
            exitProcess: { recorder.add("exit(\($0))") },
            log: { _ in }
        )
        shutdown.trigger(reason: "stdin_eof")
        #expect(await Self.waitFor(recorder, "exit(1)"))
        #expect(recorder.snapshot == ["stop", "exit(1)"])
    }

    @Test("a later trigger cuts an EOF reply drain short", arguments: ["stdout_closed", "SIGTERM", "SIGINT", "parent_exited"])
    func laterTriggerShortensTheDrain(_ reason: String) async {
        let recorder = Recorder()
        let shutdown = DisconnectShutdown(
            replyDrainSeconds: 60, drainSeconds: 0.1,
            inFlightMutation: { nil },
            pendingReplies: { 1 },
            stop: { recorder.add("stop") },
            exitProcess: { recorder.add("exit(\($0))") },
            log: { _ in }
        )
        shutdown.trigger(reason: "stdin_eof")
        for _ in 0..<5 { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(recorder.snapshot.isEmpty, "the 60 s reply drain ended on its own")
        shutdown.trigger(reason: reason)
        #expect(await Self.waitFor(recorder, "exit(1)"), "\(reason) did not cut the drain")
        #expect(recorder.snapshot == ["stop", "exit(1)"])
    }

    @Test("a later trigger never extends the drain")
    func laterTriggerNeverExtendsTheDrain() async {
        let recorder = Recorder()
        let shutdown = DisconnectShutdown(
            replyDrainSeconds: 60, drainSeconds: 0.1,
            inFlightMutation: { "track.rename" },
            stop: { recorder.add("stop") },
            exitProcess: { recorder.add("exit(\($0))") },
            log: { _ in }
        )
        shutdown.trigger(reason: "SIGHUP")
        shutdown.trigger(reason: "stdin_eof")
        #expect(await Self.waitFor(recorder, "exit(0)"), "stdin EOF extended a 0.1 s drain")
    }
}
