import Darwin
import Dispatch
import Foundation

/// #1565: the stdio server must end when its client does.
///
/// Before this, the end of stdin only ended the SDK's receive loop. Nothing noticed a client that
/// died while another process still held the write end of our stdin (the parent's exit is then not
/// an EOF), nothing handled SIGHUP, and an EPIPE on stdout was logged and ignored. The reporter
/// found ten such servers, the oldest six days old, each still polling Logic.
///
/// Every way the client can go reports here; the first report starts one bounded shutdown.
enum ClientDisconnect {
    private final class Slot: @unchecked Sendable {
        let lock = NSLock()
        var handler: (@Sendable (String) -> Void)?
    }

    private static let slot = Slot()

    /// Installed by the stdio entry point. Nil (the default) makes `report` a no-op, so a transport
    /// built in a test never ends the test process.
    static func install(_ handler: (@Sendable (String) -> Void)?) {
        slot.lock.lock()
        slot.handler = handler
        slot.lock.unlock()
    }

    /// True once the entry point owns teardown. The production `serve` then never returns into
    /// `ServerRuntimePlan`'s own stop sequence, so teardown has exactly one owner (#1565 review).
    static var ownsTeardown: Bool {
        slot.lock.lock()
        defer { slot.lock.unlock() }
        return slot.handler != nil
    }

    /// The accepted-request ledger of the production stdio transport.
    static let responses = ResponseLedger()

    /// Suspends until the process exits (or the task is cancelled, in a test).
    static func parkUntilExit() async {
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000_000) }
    }

    static func report(_ reason: String) {
        slot.lock.lock()
        let handler = slot.handler
        slot.lock.unlock()
        handler?(reason)
    }

    /// Calls `onExit` once `parent` exits. Nil when there is no parent worth watching: pid 1 means
    /// launchd started us or has already adopted us.
    static func watchParent(
        _ parent: pid_t,
        queue: DispatchQueue,
        currentParent: @escaping @Sendable () -> pid_t = { getppid() },
        onExit: @escaping @Sendable () -> Void
    ) -> DispatchSourceProcess? {
        guard parent > 1 else { return nil }
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: queue)
        source.setEventHandler { onExit() }
        source.resume()
        // A parent that exited before the source was armed never fires it; we were reparented.
        if currentParent() != parent { queue.async { onExit() } }
        return source
    }
}

/// Requests accepted from stdin that have not yet had their reply fully written to stdout.
///
/// Stdin EOF means "no more requests", not "stop answering": a reply already owed is still written
/// before the process exits (#1565 review STDIO-003, a 573 KB batch reply was cut at 64 KB).
final class ResponseLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var owed = 0
    private var failed = false

    var pending: Int { lock.lock(); defer { lock.unlock() }; return owed }
    /// A reply could not be written because stdout is gone (EPIPE).
    var flushFailed: Bool { lock.lock(); defer { lock.unlock() }; return failed }

    func accepted(_ frame: Data) {
        guard Self.expectsReply(frame) else { return }
        lock.lock(); owed += 1; lock.unlock()
    }

    func wrote(_ frame: Data) {
        guard Self.isReply(frame) else { return }
        lock.lock(); owed = max(0, owed - 1); lock.unlock()
    }

    func writeFailed() { lock.lock(); failed = true; lock.unlock() }

    /// A request with an id, a batch holding one, or a frame the SDK cannot parse (it answers that
    /// with an error). Notifications and client responses get no reply.
    static func expectsReply(_ frame: Data) -> Bool {
        guard let value = try? JSONSerialization.jsonObject(with: frame, options: [.fragmentsAllowed]) else {
            return true
        }
        if let object = value as? [String: Any] { return object["method"] != nil && object["id"] != nil }
        if let batch = value as? [Any] {
            return batch.contains { ($0 as? [String: Any]).map { $0["method"] != nil && $0["id"] != nil } ?? true }
        }
        return true
    }

    /// A response or a batch of responses; a server notification is not one.
    static func isReply(_ frame: Data) -> Bool {
        if frame.first == UInt8(ascii: "[") { return true }
        guard let object = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any] else { return false }
        return object["method"] == nil && object["id"] != nil
    }
}

/// Shutdown diagnostics that never block. Shutdown must not wait on a client that stopped
/// draining stderr, and a closed stderr must not abort the process (FileHandle raises on EBADF).
/// A line is written only if stderr accepts it at once, and is cut to PIPE_BUF so that a pipe
/// reporting writable takes it without blocking.
enum BestEffortStderr {
    static func write(_ message: String) {
        var bytes = Array(message.utf8.prefix(Int(PIPE_BUF)))
        guard !bytes.isEmpty else { return }
        if bytes.last != UInt8(ascii: "\n") { bytes[bytes.count - 1] = UInt8(ascii: "\n") }
        var pfd = pollfd(fd: STDERR_FILENO, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, 0) == 1, pfd.revents & Int16(POLLOUT) != 0 else { return }
        _ = bytes.withUnsafeBytes { Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count) }
    }
}

/// The one shutdown of the stdio server: every cause (stdin EOF or error, EPIPE on stdout, SIGHUP,
/// SIGTERM, SIGINT, the parent's exit) goes through `trigger`, and nothing else stops the server.
///
/// Order: arm the exit watchdog, make logging non-blocking, then drain, then `stop`, then exit.
/// The drain waits until every accepted request has its reply written and no mutation holds the
/// gate. A write already under way normally reaches its own end (success, refusal or its own
/// rollback). If it is still running at the drain limit it is abandoned exactly as the command
/// deadline already abandons a hung operation (#201): no new step is started and nothing is undone
/// blindly. The exit status is 0 unless a reply could not be written (EPIPE), or the watchdog fired.
final class DisconnectShutdown: @unchecked Sendable {
    /// While stdout still works (stdin ended), owed replies get this long to be written.
    static let replyDrainSeconds: TimeInterval = 10
    /// Every other cause: the mutation drain and any reply still owed get this long.
    static let drainSeconds: TimeInterval = 1.0
    /// Time for `stop` after the drain before the watchdog exits with status 1.
    static let stopSeconds: TimeInterval = 0.8

    private let lock = NSLock()
    private var started = false
    private var exited = false
    private let replyDrainSeconds: TimeInterval
    private let drainSeconds: TimeInterval
    private let stopSeconds: TimeInterval
    private let inFlightMutation: @Sendable () -> String?
    private let pendingReplies: @Sendable () -> Int
    private let flushFailed: @Sendable () -> Bool
    private let stop: @Sendable () async -> Void
    private let exitProcess: @Sendable (Int32) -> Void
    private let enterQuietLogging: @Sendable () -> Void
    private let log: @Sendable (String) -> Void

    init(
        replyDrainSeconds: TimeInterval = DisconnectShutdown.replyDrainSeconds,
        drainSeconds: TimeInterval = DisconnectShutdown.drainSeconds,
        stopSeconds: TimeInterval = DisconnectShutdown.stopSeconds,
        inFlightMutation: @escaping @Sendable () -> String?,
        pendingReplies: @escaping @Sendable () -> Int = { 0 },
        flushFailed: @escaping @Sendable () -> Bool = { false },
        stop: @escaping @Sendable () async -> Void,
        exitProcess: @escaping @Sendable (Int32) -> Void,
        enterQuietLogging: @escaping @Sendable () -> Void = {},
        log: @escaping @Sendable (String) -> Void
    ) {
        self.replyDrainSeconds = replyDrainSeconds
        self.drainSeconds = drainSeconds
        self.stopSeconds = stopSeconds
        self.inFlightMutation = inFlightMutation
        self.pendingReplies = pendingReplies
        self.flushFailed = flushFailed
        self.stop = stop
        self.exitProcess = exitProcess
        self.enterQuietLogging = enterQuietLogging
        self.log = log
    }

    var isInProgress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    /// The drain limit for a cause. Stdout is usable when stdin ended, so owed replies get time;
    /// when stdout is gone no reply can be written and only the mutation drain applies.
    func drainLimit(for reason: String) -> TimeInterval {
        reason.hasPrefix("stdin_") ? replyDrainSeconds : drainSeconds
    }

    func trigger(reason: String) {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        let drain = drainLimit(for: reason)
        let waitForReplies = reason != "stdout_closed"
        // The watchdog first, and it logs nothing: no state of stderr can hold the exit back.
        DispatchQueue.global().asyncAfter(deadline: .now() + drain + stopSeconds) { [self] in
            exitOnce(1)
        }
        enterQuietLogging()
        log("Client disconnected (\(reason)) — shutting down")
        let inFlightMutation = self.inFlightMutation
        let pendingReplies = self.pendingReplies
        let stop = self.stop
        Task.detached { [self] in
            let drainEnd = DispatchTime.now().uptimeNanoseconds + UInt64(drain * 1_000_000_000)
            while true {
                let operation = inFlightMutation()
                let owed = waitForReplies ? pendingReplies() : 0
                if operation == nil && owed == 0 { break }
                if DispatchTime.now().uptimeNanoseconds >= drainEnd {
                    log("Drain limit \(drain)s reached: abandoning \(operation ?? "no mutation") with \(owed) reply(s) unwritten")
                    break
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            // Its own bound from here: a reply drain of 10 s must not lend `stop` that time too.
            let stopLimit = self.stopSeconds
            DispatchQueue.global().asyncAfter(deadline: .now() + stopLimit) { [self] in exitOnce(1) }
            await stop()
            exitOnce(flushFailed() ? 1 : 0)
        }
    }

    private func exitOnce(_ status: Int32) {
        lock.lock()
        let first = !exited
        exited = true
        lock.unlock()
        if first { exitProcess(status) }
    }
}
