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
        var disconnected = false
        var choiceObservers: [UUID: @Sendable () -> Void] = [:]
    }

    private static let slot = Slot()

    /// Installed by the stdio entry point. Nil (the default) makes `report` a no-op, so a transport
    /// built in a test never ends the test process.
    static func install(_ handler: (@Sendable (String) -> Void)?) {
        slot.lock.lock()
        slot.handler = handler
        slot.disconnected = false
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

    // EOF ends the SDK receive loop without cancelling pending handlers.
    // Deliver that request to the same race as notifications/cancelled.
    static func observeChoices(_ cancel: @escaping @Sendable () -> Void) -> UUID? {
        let id = UUID()
        slot.lock.lock()
        guard slot.handler != nil else { slot.lock.unlock(); return nil }
        let ended = slot.disconnected
        slot.choiceObservers[id] = cancel
        slot.lock.unlock()
        if ended { cancel() }
        return id
    }

    static func removeChoiceObserver(_ id: UUID) {
        slot.lock.lock()
        slot.choiceObservers[id] = nil
        slot.lock.unlock()
    }

    static func report(_ reason: String) {
        slot.lock.lock()
        let handler = slot.handler
        slot.disconnected = true
        let cancellations = Array(slot.choiceObservers.values)
        slot.lock.unlock()
        for cancel in cancellations { cancel() }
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
///
/// Owed replies are kept per request id, not per frame (#1679 review STDIO-003): an error reply
/// to a malformed frame such as `[]` carries no id of a request read here, so it cannot settle a
/// valid batch's replies. A reply settles only the ids it names. A frame whose reply cannot be
/// tied to an id (unparseable, or a request without one) is not counted, so the ledger can only
/// err toward "still owed", never toward "all written".
final class ResponseLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var owed: [String: Int] = [:]
    private var failed = false

    var pending: Int { lock.lock(); defer { lock.unlock() }; return owed.values.reduce(0, +) }
    /// A reply could not be written because stdout is gone (EPIPE).
    var flushFailed: Bool { lock.lock(); defer { lock.unlock() }; return failed }

    func accepted(_ frame: Data) {
        let ids = Self.requestIDs(in: frame)
        guard !ids.isEmpty else { return }
        lock.lock()
        for id in ids { owed[id, default: 0] += 1 }
        lock.unlock()
    }

    func wrote(_ frame: Data) {
        let ids = Self.replyIDs(in: frame)
        guard !ids.isEmpty else { return }
        lock.lock()
        for id in ids {
            guard let count = owed[id] else { continue }
            owed[id] = count > 1 ? count - 1 : nil
        }
        lock.unlock()
    }

    func writeFailed() { lock.lock(); failed = true; lock.unlock() }

    /// The ids of the requests in a frame (a request object or a batch of them). Notifications and
    /// client responses carry no method-plus-id and are owed nothing.
    static func requestIDs(in frame: Data) -> [String] {
        guard let value = try? JSONSerialization.jsonObject(with: frame) else { return [] }
        let objects = (value as? [Any]) ?? [value]
        return objects.compactMap { item in
            guard let object = item as? [String: Any], object["method"] != nil else { return nil }
            return key(object["id"])
        }
    }

    /// The ids a reply frame answers: a response object, or each response in a batch. A server
    /// notification answers nothing.
    static func replyIDs(in frame: Data) -> [String] {
        guard let value = try? JSONSerialization.jsonObject(with: frame) else { return [] }
        let objects = (value as? [Any]) ?? [value]
        return objects.compactMap { item in
            guard let object = item as? [String: Any], object["method"] == nil else { return nil }
            return key(object["id"])
        }
    }

    /// A JSON-RPC id as a key: strings and numbers are kept apart, null and absent are no id.
    private static func key(_ id: Any?) -> String? {
        if let string = id as? String { return "s:" + string }
        if let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return "n:" + number.stringValue
        }
        return nil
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
/// blindly.
///
/// The first trigger owns the shutdown. A later trigger can only bring the drain's end earlier,
/// never later: stdout closing during an EOF reply drain ends the reply wait at once, and a signal
/// or the parent's exit caps it at `drainSeconds` from then (#1679 review STDIO-005).
///
/// The exit status is 0 only when every owed reply was written; 1 when a reply could not be
/// written (EPIPE), when the drain ended with a reply still owed, or when a watchdog fired.
final class DisconnectShutdown: @unchecked Sendable {
    /// While stdout still works (stdin ended), owed replies get this long to be written.
    static let replyDrainSeconds: TimeInterval = 10
    /// Every other cause: the mutation drain and any reply still owed get this long.
    static let drainSeconds: TimeInterval = 1.0
    /// Time for `stop` after the drain before the watchdog exits with status 1. The same 3 s the
    /// SIGTERM/SIGINT path on main gave cleanup: stopping the poller waits for an AX poll already
    /// under way, and at startup that poll can take over a second (#1679 review STDIO-006, where
    /// 0.8 s cut a SIGTERM right after initialize).
    static let stopSeconds: TimeInterval = 3.0

    private let lock = NSLock()
    private var started = false
    private var exited = false
    private var drainEnd: UInt64 = 0
    private var waitForReplies = true
    private let replyDrainSeconds: TimeInterval
    private let drainSeconds: TimeInterval
    private let stopSeconds: TimeInterval
    private let inFlightMutation: @Sendable () -> String?
    private let pendingReplies: @Sendable () -> Int
    private let flushFailed: @Sendable () -> Bool
    private let closeStartup: @Sendable () -> Void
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
        closeStartup: @escaping @Sendable () -> Void = {},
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
        self.closeStartup = closeStartup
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
        guard reason.hasPrefix("stdin_") else { return drainSeconds }
        // EOF still has a reply pipe. Checked routing may need a second
        // association walk and popup read after the destination was pressed.
        if replyDrainSeconds == Self.replyDrainSeconds, pendingReplies() > 0,
           let operation = inFlightMutation(),
           ["logic_mixer.set_input_bus_verified", "logic_mixer.ensure_aux_bus_verified",
            "logic_mixer.remove_aux_bus_verified"].contains(operation) { return 30 }
        return replyDrainSeconds
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 { UInt64(seconds * 1_000_000_000) }

    /// The first caller can join the cleanup task if its injected exit callback returns.
    @discardableResult
    func trigger(reason: String) -> Task<Void, Never>? {
        let drain = drainLimit(for: reason)
        let now = DispatchTime.now().uptimeNanoseconds
        let end = now + Self.nanoseconds(drain)
        lock.lock()
        let first = !started
        started = true
        let shortened = !first && end < drainEnd
        if first || shortened { drainEnd = end }
        if reason == "stdout_closed" { waitForReplies = false }
        lock.unlock()
        // Arm the watchdog before logging or contacting the server. A later trigger can
        // shorten the drain and arm an earlier one. The first to fire wins.
        if first || shortened || reason == "stdout_closed" {
            DispatchQueue.global().asyncAfter(deadline: .now() + drain + stopSeconds) { [self] in
                exitOnce(1, watchdog: "drain")
            }
        }
        // A request waiting for startup otherwise waits up to 15 s, longer than the drain of a client that
        // is gone. Wake it with a refusal now. Not when only stdin ended: `echo <call> | server` reads its
        // answer, so the bring-up goes on and the reply drain waits for it.
        if !reason.hasPrefix("stdin_") { closeStartup() }
        guard first else {
            log("Client disconnected (\(reason)) during shutdown — drain shortened")
            return nil
        }
        enterQuietLogging()
        log("Client disconnected (\(reason)) — shutting down")
        let inFlightMutation = self.inFlightMutation
        let pendingReplies = self.pendingReplies
        let stop = self.stop
        return Task.detached { [self] in
            var owed = 0
            while true {
                let (end, replies) = drainState()
                let operation = inFlightMutation()
                owed = replies ? pendingReplies() : 0
                if operation == nil && owed == 0 { break }
                if DispatchTime.now().uptimeNanoseconds >= end {
                    log("Drain limit reached: abandoning \(operation ?? "no mutation") with \(owed) reply(s) unwritten")
                    break
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            // Its own bound from here: a reply drain of 10 s must not lend `stop` that time too.
            let stopLimit = self.stopSeconds
            DispatchQueue.global().asyncAfter(deadline: .now() + stopLimit) { [self] in exitOnce(1, watchdog: "stop") }
            await stop()
            exitOnce(flushFailed() || owed > 0 || pendingReplies() > 0 ? 1 : 0)
        }
    }

    private func drainState() -> (end: UInt64, waitForReplies: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (drainEnd, waitForReplies)
    }

    private func exitOnce(_ status: Int32, watchdog: String? = nil) {
        lock.lock()
        let first = !exited
        exited = true
        lock.unlock()
        guard first else { return }
        // Bypass the logger and its locks, including on the watchdog path.
        let outcome = watchdog.map { $0 + " watchdog" } ?? (status == 0 ? "clean" : "reply failure")
        BestEffortStderr.write("Disconnect shutdown: \(outcome), exit \(status)\n")
        exitProcess(status)
    }
}
