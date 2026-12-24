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

    @Test("bring-up blocked 30 s: initialize and tools/list answer at once, a tool call and resource read are refused on timeout")
    func servesWhileBringUpBlocks() async throws {
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1]
        #expect(pipe(&input) == 0)
        #expect(pipe(&output) == 0)
        defer { for fd in [input[0], output[0], output[1]] { close(fd) } }

        let channelsStarted = Flag()
        let (inRead, outWrite) = (input[0], output[1])
        let overrides = LogicProServerRuntimeOverrides(
            cleanupStartupArtifacts: {},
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
        let initReply = await Self.reply(output[0], polls: 5) { $0.contains(#""id":1"#) }
        #expect(initReply.contains(#""result""#), "no initialize reply within 1 s: \(initReply)")
        Self.send(input[1], Self.initialized)

        Self.send(input[1], Self.listTools)
        let listReply = await Self.reply(output[0], polls: 5) { $0.contains(#""id":2"#) }
        #expect(listReply.contains("logic_system"), "no tools/list reply within 1 s")

        Self.send(input[1], Self.callTool)
        let callReply = await Self.reply(output[0], polls: 15) { $0.contains(#""id":3"#) }
        #expect(callReply.contains("channels_exhausted"), "tool call was not refused: \(callReply)")
        #expect(callReply.contains("timed_out"))
        #expect(!channelsStarted.isSet, "the fake bring-up should still be blocked in startPorts")

        // resources/read waits on the same readiness and says why instead of an empty answer.
        Self.send(input[1], Self.readResource)
        let readReply = await Self.reply(output[0], polls: 15) { $0.contains(#""id":4"#) }
        #expect(readReply.contains("channels_exhausted"), "resource read was not refused: \(readReply)")
        #expect(readReply.contains("timed_out"))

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

    @Test("a bring-up blocked on a semaphore runs on its own queue; initialize and tools/list still answer")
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
        let initReply = await Self.reply(output[0]) { $0.contains(#""id":1"#) }
        #expect(initReply.contains(#""result""#), "no initialize reply within 1 s while bring-up blocked a thread")
        send(Self.frame(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        send(Self.frame(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#))
        let listReply = await Self.reply(output[0]) { $0.contains(#""id":2"#) }
        #expect(listReply.contains("logic_system"), "no tools/list reply within 1 s")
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
