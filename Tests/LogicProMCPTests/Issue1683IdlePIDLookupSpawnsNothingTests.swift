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
        // Other tests may spawn concurrently; count only the PID lookups' executables.
        BoundedProcessRunner.spawnObserver = { exe, args in
            if exe == "/bin/ps" || exe == "/usr/bin/pgrep" || args.joined().contains("System Events") {
                spawns.add(exe)
            }
        }
        defer { BoundedProcessRunner.spawnObserver = nil }
        // The process-table read is the step that spawned `ps`/`pgrep` whether or not Logic
        // runs; the System Events step ran after it whenever Logic was absent.
        _ = ProcessUtils.logicProcessExistsInProcessTable()
        _ = ProcessUtils.isLogicProRunning(runtime: .production)
        let pid = ProcessUtils.logicProPID(runtime: .production)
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

    @Test("with Logic gone, the AppleScript runner spawns nothing")
    func runnerSpawnsNothingWithoutLogic() async {
        let spawns = Spawns()
        let script = AppleScriptChannel.currentDocumentPathScript()
        BoundedProcessRunner.spawnObserver = { exe, args in
            if exe == "/usr/bin/osascript", args.joined(separator: "\n").contains("path of front document") {
                spawns.add(exe)
            }
        }
        defer { BoundedProcessRunner.spawnObserver = nil }
        // The document-path read behind logic://project/info and the channel's own reads, as the
        // close publish makes them after Logic quits.
        let result = await AppleScriptChannel.executeAppleScript(script, logicPresent: { false })
        #expect(!result.isSuccess)
        #expect(spawns.all == [], "spawned \(spawns.all)")
    }
}

@Test("a pid that has exited does not count as a running Logic")
func exitedPIDIsNotAlive() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try process.run()
    process.waitUntilExit()
    #expect(ProcessUtils.pidIsAlive(getpid()))
    #expect(!ProcessUtils.pidIsAlive(process.processIdentifier))
}

@Test("a process-list cache primed with an exited Logic pid does not report Logic present")
func primedCacheWithExitedPIDIsAbsent() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try process.run()
    process.waitUntilExit()
    ProcessUtils.primeProcessListCache(process.processIdentifier)
    // Read inside the cache's 500 ms life, as the close tick right after a quit does.
    #expect(!ProcessUtils.logicProcessExistsInProcessTable())
}

@Test("a live pid counts as Logic only when its executable is in a Logic bundle")
func livePIDOfAnotherProgramIsNotLogic() {
    // This test process is alive but is not Logic, as a reused pid would be.
    #expect(!ProcessUtils.pid(getpid(), runsBundle: "com.apple.logic10"))
}

// A unit test must never reach the real Logic: osascript is refused in a test process.
@Test func osascriptIsBlockedInsideTheTestProcess() {
    installTestSpawnGuard
    #expect(BoundedProcessRunner.isTestProcess)
    let before = BoundedProcessRunner.blockedAppleScriptSpawns.count
    var result: BoundedProcessRunner.Result?
    // The spawning test fails: the guard records an issue on it, which this known-issue
    // block requires to happen.
    withKnownIssue {
        result = BoundedProcessRunner.run(
            executable: "/usr/bin/osascript",
            arguments: ["-e", "tell application id \"com.apple.logic10\" to activate"], timeout: 1
        )
    }
    #expect(result == .spawnFailed("osascript is blocked in test processes"))
    #expect(BoundedProcessRunner.blockedAppleScriptSpawns.count == before + 1)
    // A self-contained script touches no app and still runs.
    #expect(!BoundedProcessRunner.addressesTheRealApp("return 1"))
    #expect(BoundedProcessRunner.addressesTheRealApp("tell application \"System Events\" to keystroke \"a\""))
}
