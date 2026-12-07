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

/// One bounded shutdown after the client is gone.
///
/// In-flight Logic writes: a mutating operation holds the mutation gate for its whole run. The
/// shutdown first waits up to `drainSeconds` for the gate to be released, so a write already under
/// way normally reaches its own end (success, refusal or its own rollback). Only then are the poller,
/// channels and MIDI ports stopped. If the operation is still running at the drain limit, it is
/// abandoned exactly as the command deadline already abandons a hung operation (#201): no new step
/// is started, nothing is undone blindly, and the log names the operation. The client that asked for
/// it is gone and cannot receive the result either way.
final class DisconnectShutdown: @unchecked Sendable {
    static let drainSeconds: TimeInterval = 1.0
    static let totalSeconds: TimeInterval = 1.8

    private let lock = NSLock()
    private var started = false
    private var exited = false
    private let drainSeconds: TimeInterval
    private let totalSeconds: TimeInterval
    private let inFlightMutation: @Sendable () -> String?
    private let stop: @Sendable () async -> Void
    private let exitProcess: @Sendable (Int32) -> Void
    private let log: @Sendable (String) -> Void

    init(
        drainSeconds: TimeInterval = DisconnectShutdown.drainSeconds,
        totalSeconds: TimeInterval = DisconnectShutdown.totalSeconds,
        inFlightMutation: @escaping @Sendable () -> String?,
        stop: @escaping @Sendable () async -> Void,
        exitProcess: @escaping @Sendable (Int32) -> Void,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.drainSeconds = drainSeconds
        self.totalSeconds = totalSeconds
        self.inFlightMutation = inFlightMutation
        self.stop = stop
        self.exitProcess = exitProcess
        self.log = log
    }

    var isInProgress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    func trigger(reason: String) {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        log("Client disconnected (\(reason)) — shutting down")
        let total = totalSeconds
        DispatchQueue.global().asyncAfter(deadline: .now() + total) { [self] in
            log("Disconnect cleanup did not finish within \(total)s — exiting anyway")
            exitOnce(1)
        }
        let drain = drainSeconds
        let inFlightMutation = self.inFlightMutation
        let stop = self.stop
        Task.detached { [self] in
            let drainEnd = DispatchTime.now().uptimeNanoseconds + UInt64(drain * 1_000_000_000)
            while let operation = inFlightMutation() {
                if DispatchTime.now().uptimeNanoseconds >= drainEnd {
                    log("Abandoning in-flight \(operation) after \(drain)s; the client that asked for it is gone")
                    break
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            await stop()
            log("Server stopped after client disconnect")
            exitOnce(0)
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
