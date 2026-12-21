import ApplicationServices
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
            while !lock.withLock({ open }) { try? await Task.sleep(nanoseconds: 5_000_000) }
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
        for _ in 0..<1_000 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    @Test("a deadline that passes before the first physical effect refuses it: nothing is written")
    func expiryBeforeActuationWritesNothing() async throws {
        let actions = Counter()
        let (runtime, element) = Self.axRuntime(actions)
        let preWrite = Gate()
        let gate = LogicMutationGate()
        let result = await LogicProServer.runWithDeadline(
            tool: "logic_mixer", command: "set_volume", deadlineOverride: 0.05, mutationGate: gate
        ) {
            await preWrite.enterAndWait()
            _ = AXHelpers.performAction(element, kAXIncrementAction as String, runtime: runtime)
            return toolTextResult(HonestContract.encodeStateA())
        }
        preWrite.release()

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["error"] as? String == "operation_timeout")
        #expect(body["write_attempted"] as? Bool == false)
        #expect(body["effect_unknown"] as? Bool == false)
        #expect(body["later_effects_refused"] as? Bool == true)
        #expect(body["safe_to_retry"] as? Bool == true)
        #expect(await Self.poll { gate.currentOperation() == nil })
        #expect(actions.count == 0)
    }

    @Test("an effect that started owns the response: the worker answers, later effects past the deadline are refused, the gate is held")
    func startedEffectOwnsTheResponse() async throws {
        let actions = Counter()
        let (runtime, element) = Self.axRuntime(actions)
        let draining = Gate()
        let gate = LogicMutationGate(staleHolderTTL: 0.01, timedOutReclaimGrace: 0.01)
        let task = Task {
            await LogicProServer.runWithDeadline(
                tool: "logic_mixer", command: "set_volume", deadlineOverride: 0.05, mutationGate: gate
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
        #expect(await Self.poll { draining.hasEntered })
        try await Task.sleep(nanoseconds: 200_000_000)
        // The deadline has passed and must not have replied or opened the gate.
        if case .acquired = gate.acquire(operation: "logic_mixer.set_pan") {
            Issue.record("a successor acquired the gate while the single-step worker was draining")
        }
        draining.release()
        let result = await task.value

        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "B")
        #expect(body["late_effect_admitted"] as? Bool == false)
        #expect(actions.count == 1)
        #expect(gate.currentOperation() == nil)
    }

    @Test("a single-step mutation never routes through MCU")
    func singleStepExcludesMCU() async {
        let router = ChannelRouter()
        let mcu = MockChannel(id: .mcu)
        let ax = MockChannel(id: .accessibility)
        await router.register(mcu)
        await router.register(ax)
        _ = await LogicProServer.runWithDeadline(
            tool: "logic_mixer", command: "set_volume", deadlineOverride: 5, mutationGate: LogicMutationGate()
        ) {
            let routed = await OperationTraceWriteBoundaryArm.armed(nil) {
                await router.route(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.5"])
            }
            return toolTextResult(routed.message)
        }
        #expect(await mcu.executedOps.isEmpty)
        #expect(await ax.executedOps.map(\.0) == ["mixer.set_volume"])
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
}
