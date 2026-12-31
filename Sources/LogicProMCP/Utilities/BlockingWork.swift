import Foundation

/// Runs work that blocks a thread (a child process it waits for, a pipe it drains) on a dedicated
/// dispatch queue, never on the Swift cooperative pool. A blocked pool thread stalls every other
/// request the server is handling, the way OSC bring-up once stalled `initialize` (#1911).
enum BlockingWork {
    /// Child processes the server waits for: osascript, lsof, ps, helper binaries.
    static let processQueue = DispatchQueue(label: "logic-pro-mcp.blocking-process", attributes: .concurrent)

    /// The body sees the deadline and the cancellation of the call it works for. A queue has neither the task
    /// nor its task locals, so both are carried over; without them a cancelled bounce went on to Save (#2001).
    static func run<T: Sendable>(on queue: DispatchQueue = processQueue,
                                 _ body: @escaping @Sendable () -> T) async -> T {
        #if DEBUG
        let carried = InputCutOff.carried(body), isPoll = LanguageTrace.isPoll
        let body: @Sendable () -> T = { LanguageTrace.$isPoll.withValue(isPoll, operation: carried) }
        #else
        let body = InputCutOff.carried(body)
        #endif
        let context = OperationTraceContext.current, cancelled = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
                queue.async {
                    continuation.resume(returning: $callerCancelled.withValue({ cancelled.isSet }) {
                        OperationTraceContext.$current.withValue(context, operation: body)
                    })
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    @TaskLocal private static var callerCancelled: (@Sendable () -> Bool)?

    /// Whether the call was cancelled, also when asked from the queue.
    static var isCancelled: Bool { Task.isCancelled || callerCancelled?() == true }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// The label of the dispatch queue the caller runs on (test seam: proves where work ran).
    static func currentQueueLabel() -> String {
        String(cString: __dispatch_queue_get_label(nil))
    }
}
