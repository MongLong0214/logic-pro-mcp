@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// External report (Logic 13.0.1, v3.22.0): set_volume timed out with `effect_unknown`, and the
/// fader moved afterwards. The deadline replied while the detached worker kept writing. For a
/// single-step mutation the deadline now admits effects instead of abandoning them.
@Suite("Single-step mutation admission deadline")
struct SingleStepMutationDeadlineTests {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        private var entered = false
        func enterAndWait() async {
            lock.withLock { entered = true }
            while !lock.withLock({ open }) { await Task.yield() }
        }
        var hasEntered: Bool { lock.withLock { entered } }
        func release() { lock.withLock { open = true } }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// The deadline's clock: time moves only when the test advances it, and a due timer fires on
    /// the advancing call. No test waits on wall time.
    private final class VirtualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock.now
        private var timers: [(due: ContinuousClock.Instant, item: DispatchWorkItem)] = []

        var deadlineClock: LogicProServer.DeadlineClock {
            .init(now: { [self] in lock.withLock { instant } },
                  schedule: { [self] due, item in lock.withLock { timers.append((due, item)) } })
        }

        var hasTimer: Bool { lock.withLock { !timers.isEmpty } }

        func advance(seconds: Int) {
            let due: [DispatchWorkItem] = lock.withLock {
                instant = instant.advanced(by: .seconds(seconds))
                let now = instant
                let fired = timers.filter { $0.due <= now }.map(\.item)
                timers.removeAll { $0.due <= now }
                return fired
            }
            for item in due where !item.isCancelled { item.perform() }
        }
    }

    private static func axRuntime(_ actions: Counter) -> (AXHelpers.Runtime, AXUIElement) {
        let builder = FakeAXRuntimeBuilder()
        let element = builder.element(9_100)
        let runtime = builder.makeAXRuntime(
            setAttributeHandler: { _, _, _ in actions.increment(); return true },
            performActionHandler: { _, _ in actions.increment(); return true }
        )
        return (runtime, element)
    }

    private static func poll(_ condition: @escaping @Sendable () -> Bool) async -> Bool {
        for _ in 0..<1_000_000 {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @Test("a deadline that passes before the first physical effect refuses it: nothing is written")
    func expiryBeforeActuationWritesNothing() async throws {
        let actions = Counter()
        let (runtime, element) = Self.axRuntime(actions)
        let preWrite = Gate()
        let gate = LogicMutationGate()
        let clock = VirtualClock()
        let task = Task {
            await LogicProServer.runWithDeadline(
                tool: "logic_mixer", command: "set_volume", deadlineOverride: 25, mutationGate: gate,
                deadlineClock: clock.deadlineClock
            ) {
                await preWrite.enterAndWait()
                _ = AXHelpers.performAction(element, kAXIncrementAction as String, runtime: runtime)
                return toolTextResult(HonestContract.encodeStateA())
            }
        }
        #expect(await Self.poll { preWrite.hasEntered && clock.hasTimer })
        clock.advance(seconds: 26)
        let result = await task.value
        preWrite.release()

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["error"] as? String == "operation_timeout")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(!(try #require(body["effect_unknown"] as? Bool)))
        #expect(try #require(body["later_effects_refused"] as? Bool))
        #expect(try #require(body["safe_to_retry"] as? Bool))
        #expect(await Self.poll { gate.currentOperation() == nil })
        #expect(actions.count == 0)
    }

    @Test("an effect that started owns the response: the worker answers, later effects past the deadline are refused, the gate is held")
    func startedEffectOwnsTheResponse() async throws {
        let actions = Counter()
        let (runtime, element) = Self.axRuntime(actions)
        let draining = Gate()
        let gate = LogicMutationGate(staleHolderTTL: 0, timedOutReclaimGrace: 0)
        let clock = VirtualClock()
        let task = Task {
            await LogicProServer.runWithDeadline(
                tool: "logic_mixer", command: "set_volume", deadlineOverride: 25, mutationGate: gate,
                deadlineClock: clock.deadlineClock
            ) {
                _ = AXHelpers.performAction(element, kAXIncrementAction as String, runtime: runtime)
                await draining.enterAndWait()
                // Past the deadline: a new nudge is refused, the readback still runs.
                let late = AXHelpers.performAction(element, kAXIncrementAction as String, runtime: runtime)
                return toolTextResult(HonestContract.encodeStateB(
                    reason: .readbackMismatch,
                    extras: ["write_attempted": true, "late_effect_admitted": late]))
            }
        }
        #expect(await Self.poll { draining.hasEntered && clock.hasTimer })
        clock.advance(seconds: 81)
        // The deadline has passed and must not have replied or opened the gate.
        if case .acquired = gate.acquire(operation: "logic_mixer.set_pan") {
            Issue.record("a successor acquired the gate while the single-step worker was draining")
        }
        draining.release()
        let result = await task.value

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["late_effect_admitted"] as? Bool)))
        #expect(actions.count == 1)
        #expect(gate.currentOperation() == nil)
    }

    @Test("an MCU packet is the first effect: the deadline cannot reply after it, and a packet after the deadline is refused")
    func mcuPacketOwnsTheResponse() async throws {
        let packets = Counter()
        let draining = Gate()
        let clock = VirtualClock()
        let task = Task {
            await LogicProServer.runWithDeadline(
                tool: "logic_tracks", command: "mute", deadlineOverride: 25,
                mutationGate: LogicMutationGate(), deadlineClock: clock.deadlineClock
            ) {
                // The MCU channel sends through this same admission (MCUChannel.sendCommand).
                if OperationTraceContext.admitPhysicalEffect() { packets.increment() }
                await draining.enterAndWait()
                let late = OperationTraceContext.admitPhysicalEffect()
                if late { packets.increment() }
                return toolTextResult(HonestContract.encodeStateB(
                    reason: .readbackUnavailable, extras: ["write_attempted": true, "late": late]))
            }
        }
        #expect(await Self.poll { draining.hasEntered && clock.hasTimer })
        clock.advance(seconds: 30)
        draining.release()
        let body = try #require(sharedJSONObject(sharedToolText(await task.value)))
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["late"] as? Bool)))
        #expect(packets.count == 1)
    }

    @Test("a written single-step mutation retires the track, mixer and transport observations")
    func writtenMutationInvalidatesObservations() async {
        let cache = StateCache()
        await cache.updateTracks([TrackState(id: 0, name: "Inst 1", type: .softwareInstrument)])
        #expect(await cache.auditSnapshot().tracksFetchedAt > .distantPast)
        let actions = Counter()
        let (runtime, element) = Self.axRuntime(actions)
        _ = await LogicProServer.runWithDeadline(
            tool: "logic_tracks", command: "mute", deadlineOverride: 5,
            mutationGate: LogicMutationGate(), observationCache: cache
        ) {
            _ = AXHelpers.performAction(element, kAXPressAction as String, runtime: runtime)
            return toolTextResult(HonestContract.encodeStateA())
        }
        #expect(actions.count == 1)
        #expect(await cache.auditSnapshot().tracksFetchedAt == .distantPast)
    }

    @Test("a mutation outside the single-step set keeps its previous deadline semantics")
    func otherMutationsUnchanged() {
        #expect(!LogicProServer.isSingleStepMutation(tool: "logic_transport", command: "record"))
        #expect(!LogicProServer.isSingleStepMutation(tool: "logic_system", command: "saga_execute"))
        #expect(LogicProServer.isSingleStepMutation(tool: "logic_transport", command: "set_tempo"))
        #expect(LogicProServer.isSingleStepMutation(tool: "logic_tracks", command: "rename"))
    }

    /// window -> group -> group -> sheet when `deep`, window -> sheet otherwise.
    private static func sheetFixture(deep: Bool) -> AXLogicProElements.Runtime {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(9_700)
        let window = builder.element(9_701)
        let outer = builder.element(9_702)
        let inner = builder.element(9_703)
        let sheet = builder.element(9_704)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setAttribute(outer, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(inner, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
        if deep {
            builder.setChildren(window, [outer])
            builder.setChildren(outer, [inner])
            builder.setChildren(inner, [sheet])
        } else {
            builder.setChildren(window, [sheet])
        }
        return builder.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: nil)
    }

    @Test("LB-48: set_tempo's modal gate looks only where a sheet attaches; the full scan still walks the tree")
    func tempoModalScanIsScopedToDirectChildren() {
        let deep = Self.sheetFixture(deep: true)
        #expect(AccessibilityChannel.readModalSignalsAndAlertTarget(runtime: deep).signals.sheetPresent,
                "control: the general scan still finds a deep sheet")
        let scoped = AccessibilityChannel.observeTempoModal(runtime: deep)
        #expect(scoped.kind == .none)
        #expect(scoped.complete, "a node below the direct children is outside the question, not unread")

        let direct = AccessibilityChannel.observeTempoModal(runtime: Self.sheetFixture(deep: false))
        #expect(direct.kind != .none)
    }

    @Test("a sheet walk past the operation deadline stops and says so instead of running on")
    func sheetWalkStopsAtTheDeadline() {
        let context = OperationTraceContext(deadline: ContinuousClock.now.advanced(by: .seconds(-1)))
        let read = OperationTraceContext.$current.withValue(context) {
            AccessibilityChannel.readModalSignalsAndAlertTarget(runtime: Self.sheetFixture(deep: true))
        }
        #expect(!read.modalObservationIsComplete)
        #expect(read.unreadableReason?.wireReason == "deadline_reached")
    }
}

extension SingleStepMutationDeadlineTests {
    @Test(arguments: ["cancel", "preflight", "inverse"])
    func tempoEventWorkerRespectsCallerAndPhysicalDeadline(mode: String) async throws {
        let actions = Counter()
        let (runtime, element) = Self.axRuntime(actions)
        let gate = Gate()
        let clock = VirtualClock()
        let task = Task {
            await LogicProServer.runWithDeadline(tool: "logic_project", command: "set_tempo_event",
                deadlineOverride: 25, mutationGate: LogicMutationGate(), deadlineClock: clock.deadlineClock) {
                if mode == "inverse" {
                    _ = AXHelpers.performActionResult(element, kAXIncrementAction as String, runtime: runtime)
                }
                await gate.enterAndWait()
                if !Task.isCancelled {
                    _ = AXHelpers.performActionResult(element, kAXDecrementAction as String, runtime: runtime)
                }
                return toolTextResult(HonestContract.encodeStateC(error: .cancelled,
                    extras: ["cancelled": Task.isCancelled, "write_attempted": actions.count > 0]))
            }
        }
        #expect(await Self.poll { gate.hasEntered && clock.hasTimer })
        if mode == "cancel" { task.cancel() } else { clock.advance(seconds: 26) }
        gate.release()
        let response = await task.value
        let body = try #require(sharedJSONObject(sharedToolText(response)))
        if mode == "cancel" {
            let bodyCancelled = try #require(body["cancelled"] as? Bool)
            #expect(bodyCancelled)
        }
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect((mode == "inverse") ? bodyWriteAttempted : !bodyWriteAttempted)
        #expect(actions.count == (mode == "inverse" ? 1 : 0))
    }
}
