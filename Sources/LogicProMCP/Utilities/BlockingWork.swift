import Foundation

/// Runs work that blocks a thread (a child process it waits for, a pipe it drains) on a dedicated
/// dispatch queue, never on the Swift cooperative pool. A blocked pool thread stalls every other
/// request the server is handling, the way OSC bring-up once stalled `initialize` (#1911).
enum BlockingWork {
    /// Child processes the server waits for: osascript, lsof, ps, helper binaries.
    static let processQueue = DispatchQueue(label: "logic-pro-mcp.blocking-process", attributes: .concurrent)

    static func run<T: Sendable>(on queue: DispatchQueue = processQueue,
                                 _ body: @escaping @Sendable () -> T) async -> T {
        let body = InputCutOff.carried(body)
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    /// The label of the dispatch queue the caller runs on (test seam: proves where work ran).
    static func currentQueueLabel() -> String {
        String(cString: __dispatch_queue_get_label(nil))
    }
}
