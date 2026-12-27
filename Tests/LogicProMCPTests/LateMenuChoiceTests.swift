@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Move time past the deadline without delivering the timer yet. The worker must
/// refuse the choice even in that interval, and its cleanup is observable here.
final class LateMenuClock: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ContinuousClock.now
    private var instant: ContinuousClock.Instant?
    func advance(to time: ContinuousClock.Instant) { lock.withLock { instant = time } }
    func expire() { advance(to: start + .seconds(3600)) }
    var clock: LogicProServer.DeadlineClock {
        .init(now: { [self] in lock.withLock { instant ?? start } },
              schedule: { _, _ in })
    }
    var context: OperationTraceContext {
        OperationTraceContext(menuChoiceRefusal: { [self] _, _ in
            clock.now() < start + .seconds(25) ? nil : .operationTimeout
        })
    }
}

@Suite struct LateMenuChoiceTests {
    static let operations = [
        "logic_edit.create_region", "logic_edit.quantize", "logic_edit.write_chord",
        "logic_navigate.delete_marker", "logic_project.new",
        "logic_mixer.set_output_verified", "logic_mixer.set_input_bus_verified",
        "logic_mixer.set_send_output_verified", "logic_mixer.set_send_mode_verified",
        "logic_mixer.ensure_aux_bus_verified", "logic_mixer.remove_aux_bus_verified",
        "logic_mixer.insert_plugin", "logic_mixer.remove_plugin", "logic_tracks.list_library",
        "logic_plugins.get_inventory", "logic_navigate.toggle_view"
    ]

    private func parameters(_ command: String) -> [String: Value] {
        switch command {
        case "toggle_view": ["view": .string("mixer")]
        case "get_inventory": ["reveal_mixer": .bool(true)]
        default: [:]
        }
    }

    // Exercise the real request, detached worker, inherited trace and response race.
    @Test(arguments: LateMenuChoiceTests.operations, [false, true])
    func cancelAtChoice(operation: String, after: Bool) async throws {
        let parts = operation.components(separatedBy: ".")
        let params = parameters(parts[1])
        let (pause, entered) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let caller = Task {
            await LogicProServer.runWithDeadline(tool: parts[0], command: parts[1],
                commandParams: params,
                mutationGate: LogicMutationGate()) {
                await OperationTraceContext.$current.withValue(OperationTraceContext()) {
                    let ax = AccessibilityChannel(runtime: .axBacked(isTrusted: { false }, isLogicProRunning: { false }))
                    let admitted = await OperationTraceWriteBoundaryArm.armed(nil) {
                        await OperationTraceWriteBoundaryArm.commitIfArmed(route: (
                            OperationTraceContext.current?.menuRoute ?? "", ax))
                    }
                    #expect(admitted)
                    #expect(OperationTraceContext.canPrepareMenu)
                    var menus = ["borrowed", "owned"]
                    var steps: [String] = []
                    if after && OperationTraceContext.admitMenuChoice() { steps.append("picked") }
                    entered.yield(())
                    for await _ in resume { break }
                    if OperationTraceContext.admitMenuChoice() { steps.append("late") }
                    #expect(!Task.isCancelled)
                    #expect(OperationTraceContext.menuChoiceError == .cancelled)
                    #expect(steps == (after ? ["picked"] : []))
                    menus.removeLast()
                    return toolTextResult(HonestContract.encodeStateA(extras: [
                        "open_menus": menus, "steps_confirmed": steps,
                        "observed": steps.last ?? "original", "write_attempted": !steps.isEmpty
                    ]))
                }
            }
        }
        for await _ in pause { break }
        caller.cancel()
        release.yield(())
        let reply = await caller.value
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(body["open_menus"] as? [String] == ["borrowed"])
        let writeAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(body["observed"] as? String == (after ? "picked" : "original"))
        if after {
            #expect(writeAttempted)
            #expect(body["state"] as? String == "A")
            #expect(body["steps_confirmed"] as? [String] == ["picked"])
            #expect(body["cancel_received"] as? String == "after_change")
        } else {
            #expect(!writeAttempted)
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "cancelled")
        }
    }

    @Test(arguments: [false, true])
    func quantizeThroughDetachedAXWorker(after: Bool) async throws {
        let fixture = QuantizeSafetyFixture()
        let (stream, ready) = AsyncStream<@Sendable () -> Void>.makeStream()
        let caller = Task {
            await LogicProServer.runWithDeadline(tool: "logic_edit", command: "quantize",
                mutationGate: LogicMutationGate()) {
                var iterator = stream.makeAsyncIterator()
                guard let cancel = await iterator.next() else { return toolTextResult("missing caller") }
                if after { fixture.onChoice = cancel } else { fixture.onOpen = cancel }
                return toolTextResult(await fixture.run())
            }
        }
        ready.yield { caller.cancel() }
        ready.finish()
        let reply = await caller.value
        fixture.onChoice = nil
        fixture.onOpen = nil
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(fixture.popupPresses == 1)
        #expect(fixture.cleanups == 1)
        #expect(fixture.leafPresses == (after ? 1 : 0))
        #expect(fixture.currentValue == (after ? "1/16 Note" : "Off"))
        let writeAttempted = try #require(body["write_attempted"] as? Bool)
        if after {
            #expect(writeAttempted)
            #expect(body["state"] as? String == "A")
            #expect(body["after"] as? String == fixture.currentValue)
        } else {
            #expect(!writeAttempted)
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "cancelled")
        }
    }

    // The worker cannot finish until the caller has received the timeout.
    // Drive both scheduled instants explicitly so no test sleeps on wall time.
    @Test(arguments: LateMenuChoiceTests.operations, [false, true])
    func stalledReadback(operation: String, cancelled: Bool) async throws {
        let parts = operation.components(separatedBy: ".")
        let params = parameters(parts[1])
        let gate = LogicMutationGate(staleHolderTTL: 1, timedOutReclaimGrace: 1)
        let clock = LateMenuClock()
        let admission = clock.clock.now() + .seconds(10)
        let end = admission + .seconds(OperationTraceContext.menuReadbackSeconds)
        let (timers, scheduled) = AsyncStream<MutableBox<(ContinuousClock.Instant, DispatchWorkItem)>>.makeStream()
        let driver = LogicProServer.DeadlineClock(now: clock.clock.now, schedule: { instant, item in
            scheduled.yield(MutableBox((instant, item)))
        })
        let (ready, entered) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        // A regression that discards both timers must fail instead of hanging the suite.
        let unblock = DispatchWorkItem { release.finish() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: unblock)
        defer { unblock.cancel(); release.finish() }
        let caller = Task {
            await LogicProServer.runWithDeadline(tool: parts[0], command: parts[1], commandParams: params,
                deadlineOverride: 10, mutationGate: gate, deadlineClock: driver) {
                #expect(OperationTraceContext.current?.deadline == admission)
                #expect(OperationTraceContext.admitMenuChoice())
                #expect(OperationTraceContext.current?.deadline == end)
                entered.yield(())
                for await _ in resume { break }
                return toolTextResult(HonestContract.encodeStateA())
            }
        }
        for await _ in ready { break }
        if cancelled { caller.cancel() }
        var iterator = timers.makeAsyncIterator()
        let first = await iterator.next()
        let (original, timer) = try #require(first).value
        #expect(original == admission)
        clock.advance(to: original)
        timer.perform()
        scheduled.finish() // rearming is synchronous, a missing second timer fails immediately
        let second = await iterator.next()
        let (limit, watchdog) = try #require(second).value
        #expect(limit == end)
        clock.advance(to: limit)
        watchdog.perform()
        let reply = await caller.value
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(body["state"] as? String == "B")
        #expect(body["error"] as? String == "operation_timeout")
        let writeAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(writeAttempted)
        #expect(body["last_write_boundary"] as? String == "menu_choice")
        let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(body["gate_reclaim_after_sec"] == nil)
        let recovery = try #require(body["recovery_hint"] as? String)
        #expect(recovery.contains("Read back before retrying"))
        if cancelled { #expect(body["cancel_received"] as? String == "after_change") }
        if LogicProServer.isMutatingCommand(tool: parts[0], command: parts[1]) {
            #expect(body["mutation_gate"] as? String == "held_until_worker_finishes")
            #expect(gate.isHeldByEntitledHolder(now: Date().addingTimeInterval(3600)))
        }
    }

    @Test(arguments: [false, true])
    func regionDeadlineWaitsForOwnedRestoration(chosen: Bool) async throws {
        let (timer, scheduled) = AsyncStream<MutableBox<DispatchWorkItem>>.makeStream()
        let clock = LateMenuClock()
        let deadline = LogicProServer.DeadlineClock(now: clock.clock.now, schedule: { _, item in
            scheduled.yield(MutableBox(item))
        })
        let admission = clock.clock.now() + .seconds(10)
        let reply = await LogicProServer.runWithDeadline(tool: "logic_edit", command: "create_region",
            deadlineOverride: 10, mutationGate: LogicMutationGate(), deadlineClock: deadline) {
            OperationTraceContext.current?.reserveMenuCleanup?()
            if chosen { #expect(OperationTraceContext.admitMenuChoice()) }
            clock.advance(to: admission + .seconds(3))
            for await item in timer { item.value.perform(); break }
            #expect(!OperationTraceContext.admitMenuChoice())
            if chosen {
                return toolTextResult(HonestContract.encodeStateB(reason: .readbackMismatch,
                    extras: ["name": "Deluxe Classic", "name_applied": false, "playhead_restored": true]))
            }
            return toolStateCResult(.operationTimeout, extras: ["playhead_restored": true])
        }
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        let playheadRestored = try #require(body["playhead_restored"] as? Bool)
        #expect(playheadRestored)
        #expect(body["state"] as? String == (chosen ? "B" : "C"))
        if chosen { #expect(body["name"] as? String == "Deluxe Classic") }
    }

    @Test func auxDeadlineKeepsOnlyTheInverseAliveBeforeChoice() async throws {
        let clock = LateMenuClock()
        let cutoff = clock.clock.now() + .seconds(10)
        let reply = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "ensure_aux_bus_verified",
            deadlineOverride: 10, mutationGate: LogicMutationGate(), deadlineClock: clock.clock) {
            OperationTraceContext.current?.reserveMenuCleanup?()
            clock.advance(to: cutoff + .seconds(12))
            #expect(OperationTraceContext.current?.deadline == cutoff)
            OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                #expect(OperationTraceContext.current?.deadline == cutoff + .seconds(20))
                #expect(!OperationTraceContext.admitMenuChoice())
            }
            return toolStateCResult(.operationTimeout, extras: ["region_selection_restored": true])
        }
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        let restored = try #require(body["region_selection_restored"] as? Bool)
        #expect(restored)
        #expect(body["state"] as? String == "C")
    }

    @Test func checkedInputKeepsItsReadbackPastEightSeconds() async throws {
        try await checkReservedReadback("logic_mixer.set_input_bus_verified")
    }

    @Test(arguments: ["logic_mixer.ensure_aux_bus_verified", "logic_mixer.remove_aux_bus_verified",
                      "logic_tracks.list_library", "logic_plugins.get_inventory"])
    func slowMenuReadbackKeepsOriginalAdmissionCutoff(operation: String) async throws {
        try await checkReservedReadback(operation)
    }

    private func checkReservedReadback(_ operation: String) async throws {
        let parts = operation.components(separatedBy: ".")
        let (timer, scheduled) = AsyncStream<MutableBox<DispatchWorkItem>>.makeStream()
        let clock = LateMenuClock()
        let deadline = LogicProServer.DeadlineClock(now: clock.clock.now, schedule: { _, item in
            scheduled.yield(MutableBox(item))
        })
        let admission = clock.clock.now() + .seconds(10)
        let reply = await LogicProServer.runWithDeadline(tool: parts[0], command: parts[1], commandParams: parameters(parts[1]),
            deadlineOverride: 10, mutationGate: LogicMutationGate(), deadlineClock: deadline) {
            OperationTraceContext.current?.reserveMenuCleanup?()
            #expect(OperationTraceContext.admitMenuChoice())
            clock.advance(to: admission + .seconds(12))
            for await item in timer { item.value.perform(); break }
            let nested = OperationTraceContext(deadline: OperationTraceContext.current?.deadline)
            OperationTraceContext.$current.withValue(nested) {
                #expect(!OperationTraceContext.admitMenuChoice())
            }
            return toolTextResult(HonestContract.encodeStateA(extras: ["after": 6]))
        }
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(body["after"] as? Int == 6)
    }

    @Test func pluginInsertKeepsChainReadbackAfterDeadline() async throws {
        let (timer, scheduled) = AsyncStream<MutableBox<DispatchWorkItem>>.makeStream()
        let clock = LateMenuClock()
        let deadline = LogicProServer.DeadlineClock(now: clock.clock.now, schedule: { _, item in
            scheduled.yield(MutableBox(item))
        })
        let admission = clock.clock.now() + .seconds(10)
        let reply = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "insert_plugin",
            deadlineOverride: 10, mutationGate: LogicMutationGate(), deadlineClock: deadline) {
            #expect(AccessibilityChannel.admitPluginInsertChoice())
            clock.advance(to: admission + .seconds(3))
            for await item in timer { item.value.perform(); break }
            #expect(!AccessibilityChannel.admitPluginInsertChoice())
            return toolTextResult(HonestContract.encodeStateB(reason: .readbackMismatch,
                extras: ["slots_before": ["Channel EQ"], "slots_after": ["Compressor", "Channel EQ"]]))
        }
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(body["slots_before"] as? [String] == ["Channel EQ"])
        #expect(body["slots_after"] as? [String] == ["Compressor", "Channel EQ"])
    }

    @Test func deadlineAfterChoiceLeavesReadbackToWorker() async throws {
        let (timer, scheduled) = AsyncStream<MutableBox<DispatchWorkItem>>.makeStream()
        let clock = LateMenuClock()
        let deadline = LogicProServer.DeadlineClock(now: clock.clock.now, schedule: { _, item in
            scheduled.yield(MutableBox(item))
        })
        let admission = clock.clock.now() + .seconds(10)
        let reply = await LogicProServer.runWithDeadline(tool: "logic_edit", command: "create_region",
            deadlineOverride: 10, mutationGate: LogicMutationGate(), deadlineClock: deadline) {
            #expect(OperationTraceContext.admitMenuChoice())
            clock.advance(to: admission)
            for await item in timer { item.value.perform(); break }
            let nested = OperationTraceContext(deadline: OperationTraceContext.current?.deadline)
            OperationTraceContext.$current.withValue(nested) {
                #expect(!OperationTraceContext.admitMenuChoice())
            }
            return toolTextResult(HonestContract.encodeStateB(reason: .readbackMismatch,
                extras: ["region_may_exist": true, "name_applied": false]))
        }
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(body["state"] as? String == "B")
        let regionMayExist = try #require(body["region_may_exist"] as? Bool)
        #expect(regionMayExist)
        let nameApplied = try #require(body["name_applied"] as? Bool)
        #expect(!nameApplied)
    }

    // Same operation, same channel ID. Only the concrete AX implementation
    // proves that entering the channel cannot itself create the project.
    @Test(arguments: [true, false])
    func timeoutReplyPrecedesTheWorkersLastCheck(guarded: Bool) async throws {
        let router = ChannelRouter()
        if guarded {
            let builder = FakeAXRuntimeBuilder()
            let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 },
                ax: builder.makeAXRuntime(appElement: builder.element(1)),
                executeAppleScript: { _ in .error("unused") }, onScreenWindowList: { [] })
            await router.register(AccessibilityChannel(runtime: .axBacked(isTrusted: { true },
                isLogicProRunning: { true }, hasVisibleWindow: { true }, logicRuntime: runtime)))
        } else {
            await router.register(StaticResultChannel(id: .accessibility, results: ["project.new": .success("done")]))
        }
        let (timer, scheduled) = AsyncStream<MutableBox<DispatchWorkItem>>.makeStream()
        let (ready, entered) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let (done, finished) = AsyncStream<Bool>.makeStream()
        let clock = LogicProServer.DeadlineClock(now: { .now }, schedule: { _, item in scheduled.yield(MutableBox(item)) })
        let response = Task {
            await LogicProServer.runWithDeadline(tool: "logic_project", command: "new",
                mutationGate: LogicMutationGate(), deadlineClock: clock) {
                defer { entered.finish(); finished.finish() }
                let result = await OperationTraceParentBoundary.$onWriteBoundary.withValue({
                    entered.yield(())
                    for await _ in resume { break }
                    finished.yield(OperationTraceContext.admitMenuChoice())
                }) {
                    await OperationTraceWriteBoundaryArm.armed(nil) {
                        await router.route(operation: "project.new")
                    }
                }
                return toolTextResult(result)
            }
        }
        for await _ in ready { break }
        for await item in timer { item.value.perform(); break }
        let reply = await response.value
        release.finish()
        var choices = done.makeAsyncIterator()
        let choice = await choices.next()
        let allowed = try #require(choice)
        #expect(!allowed)
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(body["error"] as? String == "operation_timeout")
        #expect(body["state"] as? String == (guarded ? "C" : "B"))
        let writeAttempted = try #require(body["write_attempted"] as? Bool)
        let effectUnknown = try #require(body["effect_unknown"] as? Bool)
        if guarded {
            #expect(!writeAttempted)
            #expect(!effectUnknown)
            #expect(body["last_write_boundary"] == nil)
        } else {
            #expect(writeAttempted)
            #expect(effectUnknown)
            #expect(body["last_write_boundary"] as? String == "routed_write")
        }
    }

    @Test func inventoryWithoutWriteArmStillRecordsAnUnguardedRoute() async throws {
        let (timer, scheduled) = AsyncStream<MutableBox<DispatchWorkItem>>.makeStream()
        let clock = LogicProServer.DeadlineClock(now: { .now }, schedule: { _, item in scheduled.yield(MutableBox(item)) })
        let reply = await LogicProServer.runWithDeadline(tool: "logic_plugins", command: "get_inventory",
            commandParams: ["reveal_mixer": .bool(true)], deadlineClock: clock) {
            let osc = StaticResultChannel(id: .osc, results: [:])
            let allowed = await OperationTraceWriteBoundaryArm.commitIfArmed(route: ("plugin.get_inventory", osc))
            #expect(allowed)
            for await item in timer { item.value.perform(); break }
            return toolTextResult(HonestContract.encodeStateA())
        }
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        #expect(body["state"] as? String == "B")
        let writeAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(writeAttempted)
        let effectUnknown = try #require(body["effect_unknown"] as? Bool)
        #expect(effectUnknown)
        let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(body["last_write_boundary"] as? String == "routed_write")
    }

    @Test(arguments: [false, true])
    func menuGateBecomesReleaseOnlyAtChoice(reclaimFirst: Bool) async {
        let gate = LogicMutationGate(staleHolderTTL: 0)
        _ = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_output_verified",
            mutationGate: gate) {
            #expect(OperationTraceContext.canPrepareMenu)
            if reclaimFirst {
                #expect(gate.tryAcquire(operation: "successor") != nil)
                #expect(!OperationTraceContext.admitMenuChoice())
                #expect(OperationTraceContext.menuChoiceError == .staleSnapshot)
            } else {
                #expect(OperationTraceContext.admitMenuChoice())
                #expect(gate.tryAcquire(operation: "successor") == nil)
            }
            return toolTextResult(HonestContract.encodeStateA())
        }
        #expect(gate.currentOperation() == (reclaimFirst ? "successor" : nil))
    }

    @Test func unguardedMenuRouteRetainsGateAtDispatch() async {
        let gate = LogicMutationGate(staleHolderTTL: 0)
        _ = await LogicProServer.runWithDeadline(tool: "logic_project", command: "new", mutationGate: gate) {
            #expect(OperationTraceContext.claimDeadlineEffect("routed_write"))
            #expect(gate.tryAcquire(operation: "successor") == nil)
            return toolTextResult(HonestContract.encodeStateA())
        }
        #expect(gate.currentOperation() == nil)
    }

    @Test(arguments: [false, true])
    func inventoryCannotDispatchAfterInterruption(cancel: Bool) async throws {
        let clock = LateMenuClock()
        let (ready, entered) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let task = Task {
            await LogicProServer.runWithDeadline(tool: "logic_plugins", command: "get_inventory",
                commandParams: ["reveal_mixer": .bool(true)], deadlineClock: clock.clock) {
                entered.yield(())
                for await _ in resume { break }
                let osc = StaticResultChannel(id: .osc, results: [:])
                let allowed = await OperationTraceWriteBoundaryArm.commitIfArmed(route: ("plugin.get_inventory", osc))
                #expect(!allowed)
                return toolTextResult(HonestContract.encodeStateA())
            }
        }
        for await _ in ready { break }
        if cancel { task.cancel() } else { clock.expire() }
        release.finish()
        let result = await task.value
        let body = sharedJSONObject(sharedToolText(result))
        let writeAttempted = try #require(body?["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(body?["error"] as? String == (cancel ? "cancelled" : "operation_timeout"))
    }

    @Test func lostGateBlocksOnlyTheChoice() {
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { false })
        OperationTraceContext.$current.withValue(context) {
            #expect(!OperationTraceContext.admitMenuChoice())
            #expect(OperationTraceContext.admitPhysicalEffect())
        }
    }

    @Test(arguments: [true, false])
    func removePlugin(expired: Bool) async throws {
        let b = FakeAXRuntimeBuilder(), clock = LateMenuClock()
        let app = b.element(1), menu = b.element(2)
        let category = try #require(AccessibilityChannel.pluginInsertSpec(named: "Compressor")?.menuPaths
            .first { $0.count > 2 }?.first)
        let entries = ["No Plug-in", category, "Utility", "Audio Units"].enumerated().map { offset, title in
            let item = b.element(10 + offset)
            b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            return item
        }
        b.setRole(menu, kAXMenuRole as String)
        b.setChildren(menu, entries)
        b.setChildren(app, [menu])
        let ax = b.makeAXRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { element, action in
            if (element == menu && action == kAXCancelAction as String)
                || (element == entries[0] && action == kAXPressAction as String) {
                b.setChildren(app, [])
            }
            return true
        })
        if expired { clock.expire() }
        let picked = await OperationTraceContext.$current.withValue(clock.context) {
            await AccessibilityChannel.pressLiveNoPluginItem(app, runtime: ax)
        }
        do {
            let held = (picked == true) == !expired
            #expect(held)
        }
        #expect(ax.children(app).isEmpty)
        #expect(b.allActionCalls.map { $0.elementID } == [b.elementID(expired ? menu : entries[0])])
    }

    @Test(arguments: [false, true])
    func sendGateReclaimAndChoiceCannotBothWin(choiceFirst: Bool) async {
        let gate = LogicMutationGate(staleHolderTTL: 1)
        _ = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_output_verified",
                                                 mutationGate: gate) {
            #expect(OperationTraceContext.canPrepareMenu)
            if choiceFirst { #expect(OperationTraceContext.admitMenuChoice()) }
            let successor = gate.tryAcquire(operation: "successor", now: Date().addingTimeInterval(60))
            if choiceFirst {
                #expect(successor == nil)
            } else {
                #expect(successor != nil)
                #expect(!OperationTraceContext.admitMenuChoice())
                #expect(OperationTraceContext.menuChoiceError == .staleSnapshot)
            }
            return toolTextResult("done")
        }
        #expect(gate.currentOperation() == (choiceFirst ? nil : "successor"))
    }
}
