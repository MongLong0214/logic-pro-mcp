import Darwin
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1911: `initialize` and `tools/list` never wait on MIDI ports, channels or the poller. A tool
/// call waits for bring-up, bounded, and is refused honestly when it is not ready. Waits are counts
/// of 200 ms polls, not clock readings (#804).
@Suite("#1911: serve before hardware bring-up", .serialized)
struct Issue1911ServeBeforeBringUpTests {
    private static func frame(_ json: String) -> Data { Data((json + "\n").utf8) }

    private static let initialize = frame(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":"#
        + #"{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"issue1911","version":"0"}}}"#)
    private static let initialized = frame(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
    private static let listTools = frame(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#)
    private static let callTool = frame(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":"#
        + #"{"name":"logic_system","arguments":{"command":"help"}}}"#)
    private static let readResource = frame(#"{"jsonrpc":"2.0","id":4,"method":"resources/read","params":"#
        + #"{"uri":"logic://transport/state"}}"#)

    private static func read(_ fd: Int32, polls: Int, until stop: (String) -> Bool) -> String {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        for _ in 0..<polls where !stop(String(decoding: collected, as: UTF8.self)) {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            collected.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: collected, as: UTF8.self)
    }

    /// The blocking read runs on its own queue so it never holds a Swift concurrency thread the
    /// server needs to answer: under a full parallel test run that starved the server.
    private static func reply(_ fd: Int32, polls: Int, until stop: @escaping @Sendable (String) -> Bool) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: read(fd, polls: polls, until: stop)) }
        }
    }

    private static func send(_ fd: Int32, _ data: Data) {
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test("only valid calls, reads and subscriptions trigger bring-up", arguments: ["tools/call", "resources/read", "resources/subscribe"])
    func servesWhileBringUpBlocks(first: String) async throws {
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1]
        #expect(pipe(&input) == 0)
        #expect(pipe(&output) == 0)
        defer { for fd in [input[0], output[0], output[1]] { close(fd) } }

        let channelsStarted = Flag(), maintenance = Flag()
        let (inRead, outWrite) = (input[0], output[1])
        let overrides = LogicProServerRuntimeOverrides(
            cleanupStartupArtifacts: { maintenance.set() },
            startPorts: { try await Task.sleep(nanoseconds: 30_000_000_000) },
            registerChannels: {},
            startChannels: {
                channelsStarted.set()
                return .init(started: [], failures: [:], degraded: [:])
            },
            startPoller: {},
            serve: nil,
            stopPoller: {},
            stopChannels: {},
            stopPorts: {},
            makeTransport: {
                SerializedStdioTransport(input: inRead, output: outWrite,
                                         onPeerGone: { _ in }, responseLedger: ResponseLedger())
            }
        )
        let server = LogicProServer(runtimeOverrides: overrides, pollerRuntime: .fastTest, startupReadinessTimeout: 0.5)
        let finished = Flag()
        let running = Task {
            defer { finished.set() }
            try await server.start()
        }
        defer { running.cancel() }

        Self.send(input[1], Self.initialize)
        let initReply = await Self.reply(output[0], polls: 5) { $0.contains("\n") }
        #expect(initReply.contains(#""result""#), "no initialize reply within 1 s: \(initReply)")
        Self.send(input[1], Self.initialized)

        Self.send(input[1], Self.listTools)
        let listReply = await Self.reply(output[0], polls: 5) { $0.contains("\n") }
        #expect(listReply.contains("logic_system"), "no tools/list reply within 1 s")

        for (i, request) in [
            #""method":"ping""#,
            #""method":"prompts/list""#,
            #""method":"prompts/get","params":{"name":"missing"}"#,
            #""method":"resources/list""#,
            #""method":"resources/templates/list""#,
            #""method":"resources/subscribe","params":{"uri":"logic://unknown"}"#,
            #""method":"resources/read","params":{"uri":"logic://unknown"}"#,
            #""method":"tools/call","params":{"name":"logic_mixer","arguments":{"command":"set_plugin_param"}}"#,
            #""method":"tools/call","params":{"name":"missing","arguments":{"command":"help"}}"#,
            #""method":"tools/call","params":{"name":"logic_system","arguments":{}}"#,
            #""method":"tools/call","params":{"name":"logic_system","arguments":{"command":"missing"}}"#,
            #""method":"tools/call","params":{"name":"logic_system","arguments":{"command":"setup_arm_key"}}"#,
            #""method":"tools/call","params":{"name":"logic_system","arguments":{"command":"setup_midi_key_commands"}}"#,
            #""method":"tools/call","params":{"name":"logic_system","arguments":{"command":"setup_control_surface"}}"#,
        ].enumerated() {
            Self.send(input[1], Self.frame(#"{"jsonrpc":"2.0","id":\#(10+i),\#(request)}"#))
            let response = await Self.reply(output[0], polls: 15) { $0.contains("\n") }
            #expect(!response.isEmpty)
            #expect(!maintenance.isSet, "unnecessary bring-up for \(request)")
        }
        let subscribe = Self.frame(#"{"jsonrpc":"2.0","id":5,"method":"resources/subscribe","params":{"uri":"logic://transport/state"}}"#)
        Self.send(input[1], first == "tools/call" ? Self.callTool : first == "resources/read" ? Self.readResource : subscribe)
        let reply = await Self.reply(output[0], polls: 15) { $0.contains("\n") }
        #expect(reply.contains("channels_exhausted"), "no refusal for \(first): \(reply)")
        #expect(reply.contains("timed_out"))
        #expect(maintenance.isSet)
        #expect(!channelsStarted.isSet)

        // Shutdown while bring-up is still blocked: stdin EOF ends the run within the grace.
        close(input[1])
        for _ in 0..<25 where !finished.isSet { try await Task.sleep(nanoseconds: 200_000_000) }
        #expect(finished.isSet, "server did not stop while bring-up was blocked")
        #expect(!channelsStarted.isSet, "bring-up went on after shutdown")
    }

    @Test("a failed bring-up is reported to a tool call, not hidden")
    func failedBringUpIsReported() async throws {
        let readiness = StartupReadiness()
        readiness.fail("Channel startup failed — mcu: missing")
        let refusal = await LogicProServer.startupNotReadyResult(
            tool: "logic_transport", readiness: readiness, timeout: 5
        )
        let result = try #require(refusal)
        let isError = try #require(result.isError)
        let text: String
        if case let .text(body, _, _) = result.content.first { text = body } else { text = "" }
        #expect(isError)
        #expect(text.contains("channels_exhausted"))
        #expect(text.contains("mcu: missing"))

        let ready = StartupReadiness()
        ready.markReady()
        #expect(await LogicProServer.startupNotReadyResult(tool: "logic_transport", readiness: ready, timeout: 5) == nil)
    }
}

/// #1911: bring-up that blocks threads (CoreMIDI creation, subprocess probes) must not take the
/// cooperative pool's last thread from the handlers that answer `initialize`.
@Suite("#1911: blocking bring-up runs off the concurrency pool", .serialized)
struct Issue1911BringUpOffPoolTests {
    private final class LabelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        func set(_ label: String) { lock.lock(); stored = label; lock.unlock() }
        var value: String? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private static func frame(_ json: String) -> Data { Data((json + "\n").utf8) }

    /// A thread-blocking wait, as CoreMIDI creation and subprocess probes do.
    private static func block(_ semaphore: DispatchSemaphore, seconds: Int) {
        _ = semaphore.wait(timeout: .now() + .seconds(seconds))
    }

    @Test("a first demand blocked on a semaphore runs on its own queue")
    func answersWhileBringUpBlocksAThread() async throws {
        guard #available(macOS 15.0, *) else { return }
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1]
        #expect(pipe(&input) == 0)
        #expect(pipe(&output) == 0)
        defer { for fd in [input[0], output[0], output[1]] { close(fd) } }

        // Holding the shared pool here would starve the suites running beside this one, so the
        // test checks the structure instead: the blocking bring-up step runs on the bring-up
        // queue, not on a pool thread, and the protocol is answered while it is blocked.
        let bringUpGate = DispatchSemaphore(value: 0)
        let queueLabel = LabelBox()
        defer { for _ in 0...ProcessInfo.processInfo.activeProcessorCount { bringUpGate.signal() } }

        let (inRead, outWrite) = (input[0], output[1])
        let overrides = LogicProServerRuntimeOverrides(
            cleanupStartupArtifacts: {},
            startPorts: {
                // As many blocking steps as the pool has threads: on the shared pool this would
                // leave nothing to answer initialize.
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
                        group.addTask {
                            queueLabel.set(String(cString: __dispatch_queue_get_label(nil)))
                            Self.block(bringUpGate, seconds: 30)
                        }
                    }
                }
            },
            registerChannels: {},
            startChannels: { .init(started: [], failures: [:], degraded: [:]) },
            startPoller: {},
            serve: nil,
            stopPoller: {},
            stopChannels: {},
            stopPorts: {},
            makeTransport: {
                SerializedStdioTransport(input: inRead, output: outWrite,
                                         onPeerGone: { _ in }, responseLedger: ResponseLedger())
            }
        )
        let server = LogicProServer(runtimeOverrides: overrides, pollerRuntime: .fastTest, startupReadinessTimeout: 0.5)
        let running = Task { try await server.start() }
        defer { running.cancel() }

        let send = { (data: Data) in _ = data.withUnsafeBytes { Darwin.write(input[1], $0.baseAddress, $0.count) } }
        send(Self.frame(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"issue1911","version":"0"}}}"#))
        let initReply = await Self.reply(output[0]) { $0.contains("\n") }
        #expect(initReply.contains(#""result""#), "no initialize reply within 1 s while bring-up blocked a thread")
        send(Self.frame(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        send(Self.frame(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#))
        let listReply = await Self.reply(output[0]) { $0.contains("\n") }
        #expect(listReply.contains("logic_system"), "no tools/list reply within 1 s")
        #expect(queueLabel.value == nil)
        send(Self.frame(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"logic_system","arguments":{"command":"help"}}}"#))
        _ = await Self.reply(output[0]) { $0.contains("timed_out") }
        #expect(queueLabel.value == "logic-pro-mcp.bring-up", "bring-up ran on \(queueLabel.value ?? "nil")")
        close(input[1])
    }

    /// Up to five 200 ms polls, read on a GCD queue so this never holds a pool thread.
    private static func reply(_ fd: Int32, until stop: @escaping @Sendable (String) -> Bool) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 65536)
                for _ in 0..<5 where !stop(String(decoding: collected, as: UTF8.self)) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    guard poll(&pfd, 1, 200) > 0 else { continue }
                    let n = Darwin.read(fd, &buffer, buffer.count)
                    if n <= 0 { break }
                    collected.append(contentsOf: buffer[0..<n])
                }
                continuation.resume(returning: String(decoding: collected, as: UTF8.self))
            }
        }
    }
}

@Test func reservationIsRetryableAndOnlyTheOwnersDescendantsAreExempt() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
    try #require(fd >= 0)
    defer { close(fd); try? FileManager.default.removeItem(at: url) }
    let ready = StartupReadiness()
    ready.arm(usage: LogicUseLock(path: url.path)) { ready.markReady() }
    try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    let owner = Array(String(getppid()).utf8)
    try #require(owner.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == owner.count)
    let descendant = LogicUseLock(path: url.path)
    #expect(descendant.canStart())
    try #require(ftruncate(fd, 0) == 0)
    #expect(await ready.wait(timeout: 0.01) == .reserved)
    #expect(ready.current == .pending)
    try #require(flock(fd, LOCK_UN) == 0)
    #expect(await ready.wait(timeout: 2) == .ready)
    #expect(LogicUseLock(path: url.path).canStart())
    withExtendedLifetime(ready) {
        #expect(flock(fd, LOCK_EX | LOCK_NB) != 0)
    }
    #expect(LogicUseLock(path: url.appendingPathComponent("missing").path).canStart())
}
