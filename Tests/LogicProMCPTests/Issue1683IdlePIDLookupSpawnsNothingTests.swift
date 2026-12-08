import Foundation
import Testing
@testable import LogicProMCP

/// #1683 — with Logic Pro closed, every background poll tick spawned `ps`, `pgrep` and an
/// `osascript` against System Events to look for Logic's PID, and each `osascript` run leaked a
/// WindowServer port on macOS 27.2. The PID lookups now read the process table in-process.
@Suite("Issue1683IdleLogicClosedSpawnsNothing", .serialized)
struct Issue1683IdlePIDLookupSpawnsNothingTests {
    final class Spawns: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
    }

    @Test("Logic PID lookups spawn no subprocess")
    func pidLookupsSpawnNothing() async throws {
        // Let any process-list cache an earlier test filled expire, so the lookup really runs.
        try await Task.sleep(nanoseconds: 700_000_000)
        let spawns = Spawns()
        let pid = BoundedProcessRunner.$spawnObserver.withValue({ spawns.add($0) }) {
            // The process-table read is the step that spawned `ps`/`pgrep` whether or not Logic
            // runs; the System Events step ran after it whenever Logic was absent.
            _ = ProcessUtils.logicProcessExistsInProcessTable()
            _ = ProcessUtils.isLogicProRunning(runtime: .production)
            return ProcessUtils.logicProPID(runtime: .production)
        }
        #expect(spawns.all == [], "spawned \(spawns.all)")
        // The in-process table agrees with `ps` about this process itself.
        #expect(ProcessUtils.inProcessProcessList().contains("\(getpid()) /"))
        if let pid { #expect(pid > 0) }
    }

    @Test("with no Logic process the background loop runs no read at all")
    func absentLogicRunsNoCycleReads() async {
        let reads = Spawns()
        let sleeps = Spawns()
        let (loopEnded, endLoop) = AsyncStream<Void>.makeStream()
        var runtime = StatePoller.Runtime(
            hasVisibleWindow: { reads.add("window"); return true },
            projectChooserVisible: { reads.add("chooser"); return false },
            dialogPresent: { reads.add("dialog"); return false },
            sleep: { _ in
                sleeps.add("tick")
                if sleeps.all.count >= 5 { endLoop.finish(); throw CancellationError() }
                await Task.yield()
            },
            blockingDialogInfo: { reads.add("blockingDialog"); return nil },
            projectFileReader: .unavailable,
            keyboardFocus: { reads.add("focus"); return .notTextEditing }
        )
        runtime.logicProcessExists = { false }
        let cache = StateCache()
        let poller = StatePoller(axChannel: AccessibilityChannel(), cache: cache, runtime: runtime)
        await poller.start()
        for await _ in loopEnded {}
        await poller.stop()
        #expect(sleeps.all.count == 5)
        #expect(reads.all == [], "read \(reads.all)")
        let hasDocument = await cache.getHasDocument()
        #expect(!hasDocument, "an absent Logic leaves no cached document")
    }
}
