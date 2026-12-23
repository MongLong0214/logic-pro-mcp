import Darwin
import Foundation
import CoreGraphics
import Testing
@testable import LogicProMCP

final class CGEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var postedEvents: [(keyCode: CGKeyCode, flags: CGEventFlags, pid: pid_t)] = []
    var failAtEventIndex: Int?

    func post(keyCode: CGKeyCode, flags: CGEventFlags, pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let eventIndex = postedEvents.count
        if failAtEventIndex == eventIndex {
            return false
        }
        postedEvents.append((keyCode: keyCode, flags: flags, pid: pid))
        return true
    }

    func snapshot() -> [(keyCode: CGKeyCode, flags: CGEventFlags, pid: pid_t)] {
        lock.lock()
        defer { lock.unlock() }
        return postedEvents
    }
}

/// `screen` is the window server goto_position reads (#1038); without one the list does not read
/// and goto_position refuses before its first key.
private func makeCGEventRuntime(
    isRunning: Bool = true,
    pid: pid_t? = 42,
    recorder: CGEventRecorder = CGEventRecorder(),
    screen: GotoDialogScreen? = nil
) -> CGEventChannel.Runtime {
    let post: @Sendable (CGKeyCode, CGEventFlags, pid_t) -> Bool = { keyCode, flags, pid in
        recorder.post(keyCode: keyCode, flags: flags, pid: pid)
    }
    return CGEventChannel.Runtime(
        isLogicProRunning: { isRunning },
        logicProPID: { pid },
        postKeyEvent: screen.map { $0.observing(post) } ?? post,
        sleepMicros: { _ in },
        onScreenWindowList: { screen?.windows() }
    )
}

@Test func testCGEventGotoPositionSequenceForBarFormat() {
    let sequence = CGEventChannel.gotoPositionSequence(for: "12.1.1.1")
    #expect(sequence != nil)
    #expect(sequence?.first?.keyCode == 44) // slash opens dialog
    #expect(sequence?.last?.keyCode == 36)  // return confirms
    #expect((sequence?.contains(where: { $0.keyCode == 47 }))!) // period
}

@Test func testCGEventGotoPositionSequenceRejectsUnsupportedCharacters() {
    let sequence = CGEventChannel.gotoPositionSequence(for: "Verse-A")
    #expect(sequence == nil)
    #expect(CGEventChannel.gotoPositionSequence(for: "01:02:03:04") == nil)
}

@Test func testCGEventKeyStrokeMapsSupportedCharacters() {
    #expect(CGEventChannel.keyStroke(for: "0") == .init(keyCode: 29, flags: [], text: "0"))
    #expect(CGEventChannel.keyStroke(for: "7") == .init(keyCode: 26, flags: [], text: "7"))
    #expect(CGEventChannel.keyStroke(for: ".") == .init(keyCode: 47, flags: [], text: "."))
    #expect(CGEventChannel.keyStroke(for: ":") == nil)
    #expect(CGEventChannel.keyStroke(for: "V") == nil)
    #expect(CGEventChannel.Shortcut.option(12) == .init(keyCode: 12, flags: .maskAlternate))
}

@Test func testCGEventHealthReflectsRuntimeState() async {
    let notRunning = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(isRunning: false, pid: nil))
    let missingPID = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(isRunning: true, pid: nil))
    let healthy = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime())

    let unavailable = await notRunning.healthCheck()
    #expect(!(unavailable.available))
    #expect(unavailable.detail.contains("not running"))

    let missingPIDHealth = await missingPID.healthCheck()
    #expect(!(missingPIDHealth.available))
    #expect(missingPIDHealth.detail.contains("Cannot determine"))

    let healthyState = await healthy.healthCheck()
    #expect(healthyState.available)
    #expect(healthyState.detail == "CGEvent ready")
}

@Test func testCGEventExecuteRequiresRunningLogicProProcess() async {
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(pid: nil))
    let result = await channel.execute(operation: "transport.pause", params: [:])
    #expect(!result.isSuccess)
    #expect(result.message.contains("not running"))
}

@Test func testCGEventExecuteRejectsUnknownOperation() async {
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime())
    let result = await channel.execute(operation: "view.toggle_arranger", params: [:])
    #expect(!result.isSuccess)
    #expect(result.message.contains("No keyboard shortcut mapped"))
}

@Test func testCGEventExecutePostsMappedShortcut() async throws {
    let recorder = CGEventRecorder()
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: recorder))

    let result = await channel.execute(operation: "track.create_audio", params: [:])
    #expect(result.isSuccess)

    let events = recorder.snapshot()
    try #require(events.count == 1)
    #expect(events.first?.keyCode == 0)
    #expect(events.first?.flags == [.maskCommand, .maskAlternate])
    #expect(events.first?.pid == 42)
    #expect(result.message.contains("\"sent\":true"))
}

@Test func testCGEventExecuteReportsPostingFailure() async {
    let recorder = CGEventRecorder()
    recorder.failAtEventIndex = 0
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: recorder))

    let result = await channel.execute(operation: "track.create_audio", params: [:])
    #expect(!result.isSuccess)
    #expect(result.message.contains("Failed to post CGEvent"))
}

@Test func testCGEventExecuteRejectsUnsupportedGotoFormat() async {
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime())
    let result = await channel.execute(
        operation: "transport.goto_position",
        params: ["position": "Verse-A"]
    )
    #expect(!result.isSuccess)
    #expect(result.message.contains("Unsupported position format"))
}

@Test func testCGEventExecutePostsGotoPositionSequence() async {
    let recorder = CGEventRecorder()
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: recorder, screen: GotoDialogScreen(pid: 42)))

    let result = await channel.execute(
        operation: "transport.goto_position",
        params: ["position": "12.1.1.1"]
    )
    #expect(result.isSuccess)

    let events = recorder.snapshot()
    #expect(events.count == 10)
    #expect(events.first?.keyCode == 44)
    #expect(events.last?.keyCode == 36)
    #expect(events.filter { $0.keyCode == 47 }.count == 3)
}

@Test func testCGEventExecuteSupportsTimeAliasAndDefaultPosition() async {
    let aliasRecorder = CGEventRecorder()
    let aliasChannel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: aliasRecorder, screen: GotoDialogScreen(pid: 42)))

    let aliasResult = await aliasChannel.execute(
        operation: "transport.goto_position",
        params: ["time": "7.1.1.1"]
    )
    #expect(aliasResult.isSuccess)
    #expect(aliasResult.message.contains("\"position\":\"7.1.1.1\""))

    let defaultRecorder = CGEventRecorder()
    let defaultChannel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: defaultRecorder, screen: GotoDialogScreen(pid: 42)))
    let defaultResult = await defaultChannel.execute(
        operation: "transport.goto_position",
        params: [:]
    )
    #expect(defaultResult.isSuccess)
    #expect(defaultResult.message.contains("\"position\":\"1.1.1.1\""))
}

@Test func testCGEventExecuteReportsGotoPositionPostingFailure() async {
    let recorder = CGEventRecorder()
    recorder.failAtEventIndex = 2
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: recorder, screen: GotoDialogScreen(pid: 42)))

    let result = await channel.execute(
        operation: "transport.goto_position",
        params: ["position": "1.1.1.1"]
    )
    #expect(!result.isSuccess)
    #expect(result.message.contains("Failed to post CGEvent sequence"))
}

@Test func testCGEventExecuteReportsGotoPositionFailureOnFirstShortcut() async {
    let recorder = CGEventRecorder()
    recorder.failAtEventIndex = 0
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: recorder, screen: GotoDialogScreen(pid: 42)))

    let result = await channel.execute(
        operation: "transport.goto_position",
        params: ["position": "1.1.1.1"]
    )
    #expect(!result.isSuccess)
    #expect(result.message.contains("Failed to post CGEvent sequence"))
    #expect(recorder.snapshot().isEmpty)
}

@Test func testCGEventStartReturnsWithoutThrowingInBothRuntimeStates() async throws {
    let notRunning = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(isRunning: false))
    let running = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(isRunning: true))

    try await notRunning.start()
    try await running.start()
}

@Test(processInspectionUnavailableInSandbox)
func testCGEventProductionRuntimeSmokeExecutesWithoutCrash() {
    let runtime = CGEventChannel.Runtime.production

    _ = runtime.isLogicProRunning()
    _ = runtime.logicProPID()
    runtime.sleepMicros(0)
    // postKeyEvent's Bool result is environment-dependent (true only with a real
    // event tap); this smoke test asserts the production runtime drives the full
    // path without crashing.
    _ = runtime.postKeyEvent(0, [], getpid())
    // #1039: the real TIS read runs to completion; its value depends on the host.
    _ = runtime.currentInputSource()
    // #1039: so does the layout read. `selectInputSource` is not called: it would change the
    // host's input source.
    _ = runtime.asciiCapableLayoutID()
}

// MARK: - T1: project.new has no CGEvent keystroke (#1029)

// project.new routes [.accessibility] only, and Command-N is Apple's `New from Template`, not
// `New Empty Project`. Kills: `"project.new": .cmd(45)` restored to keyMap.
@Test func testProjectNewCGEventPostsNothing() async {
    let recorder = CGEventRecorder()
    let channel = CGEventChannel(keys: keysOfEveryKind, runtime: makeCGEventRuntime(recorder: recorder))

    let result = await channel.execute(operation: "project.new", params: [:])
    #expect(!result.isSuccess)
    #expect(recorder.snapshot().isEmpty)
}

@Test func testProjectNewRoutingHasOnlyExactQualifiedAX() {
    let routes = ChannelRouter.v2RoutingTable["project.new"]
    #expect(routes == [.accessibility])
}
