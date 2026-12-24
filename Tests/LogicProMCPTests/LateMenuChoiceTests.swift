@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// Move time past the deadline without delivering the timer yet. The worker must
/// refuse the choice even in that interval, and its cleanup is observable here.
final class LateMenuClock: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ContinuousClock.now
    private var expired = false
    func expire() { lock.withLock { expired = true } }
    var clock: LogicProServer.DeadlineClock {
        .init(now: { [self] in lock.withLock { expired ? start + .seconds(3600) : start } },
              schedule: { _, _ in })
    }
    var context: OperationTraceContext {
        OperationTraceContext(admitMenuChoice: { [self] _ in clock.now() < start + .seconds(25) })
    }
}

@Suite struct LateMenuChoiceTests {
    @Test func timeoutReplyPrecedesTheWorkersLastCheck() async throws {
        let (timer, scheduled) = AsyncStream<MutableBox<DispatchWorkItem>>.makeStream()
        let (ready, entered) = AsyncStream<Bool>.makeStream()
        let (resume, release) = AsyncStream<Bool>.makeStream()
        let (done, finished) = AsyncStream<Bool>.makeStream()
        let clock = LogicProServer.DeadlineClock(now: { .now }, schedule: { _, item in scheduled.yield(MutableBox(item)) })
        let response = Task {
            await LogicProServer.runWithDeadline(tool: "logic_navigate", command: "delete_marker",
                mutationGate: LogicMutationGate(), deadlineClock: clock) {
                entered.yield(OperationTraceContext.claimDeadlineEffect("routed_write"))
                for await _ in resume { break }
                finished.yield(OperationTraceContext.admitMenuChoice())
                return toolTextResult(HonestContract.encodeStateA())
            }
        }
        for await claimed in ready { #expect(claimed); break }
        for await item in timer { item.value.perform(); break }
        let reply = await response.value
        release.yield(true)
        for await allowed in done { #expect(!allowed); break }
        let body = try #require(sharedJSONObject(sharedToolText(reply)))
        do {
            let held = body["effect_unknown"] as? Bool == true
            #expect(held)
        }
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
}
