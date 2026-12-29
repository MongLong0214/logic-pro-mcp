import Foundation
import Testing
@testable import LogicProMCP

/// Target not proved: nothing is sent and another channel may try. Anything else may have reached
/// Logic, so the operation is not sent a second time.
@Suite("Outcome: one write per request")
struct NativeOutcomeRoutingTests {
    /// Every row with a second route, driven through the real table.
    static let multiRouteOperations = ChannelRouter.v2RoutingTable.keys.filter { chain($0).count > 1 }.sorted()

    /// An indexed level goes to the surface only when that channel binds the strip itself. A mock
    /// cannot, so the router leaves it out and the request starts at the next route (#862).
    private static func chain(_ operation: String) -> [ChannelID] {
        let level = operation == "mixer.set_volume" || operation == "mixer.set_pan"
        return (ChannelRouter.v2RoutingTable[operation] ?? []).filter { !level || $0 != .mcu }
    }

    @Test("a surface that cannot bind the strip gets no level, and the next route gets it once",
          arguments: ["mixer.set_volume", "mixer.set_pan"])
    func unboundSurfaceIsLeftOut(operation: String) async {
        let router = ChannelRouter()
        let surface = MockChannel(id: .mcu), control = MockChannel(id: .accessibility)
        await router.register(surface)
        await router.register(control)
        #expect(await router.route(operation: operation).isSuccess)
        #expect(await surface.executedOps.isEmpty)
        #expect(await control.executedOps.count == 1)
    }

    private func answers(_ operation: String, first: (ChannelID) -> MockChannel) async -> (ChannelResult, second: Int) {
        let chain = Self.chain(operation)
        let router = ChannelRouter()
        let second = MockChannel(id: chain[1])
        await router.register(first(chain[0]))
        await router.register(second)
        let result = await router.route(operation: operation)
        return (result, await second.executedOps.count)
    }

    @Test("an unknown result is never followed by a second write", arguments: multiRouteOperations)
    func unknownResultEndsTheRequest(operation: String) async {
        let (result, second) = await answers(operation) { MockChannel(id: $0, failWith: "the answer was lost") }
        #expect(!result.isSuccess)
        #expect(second == 0)
    }

    @Test("a write that did not land is answered with its reading, not sent elsewhere", arguments: multiRouteOperations)
    func mismatchEndsTheRequest(operation: String) async {
        let reading = HonestContract.encodeStateC(
            error: .readbackMismatch, hint: "reads 3, not 5", extras: ["observed": 3, "write_attempted": true])
        let (result, second) = await answers(operation) { MockChannel(id: $0, failWith: reading) }
        #expect(result.message == reading)
        #expect(second == 0)
    }

    @Test("nothing sent goes on to the next route", arguments: multiRouteOperations)
    func nothingSentGoesOn(operation: String) async {
        let (result, second) = await answers(operation) { MockChannel(id: $0, notSent: "target not proved") }
        #expect(result.isSuccess)
        #expect(second == 1)
    }

    /// `close` takes longer than the script's limit on a large project: the Apple Event is out, and
    /// Close Project by key would close whatever project comes to the front next.
    @Test("a close that ran out of time is never followed by a second close")
    func timedOutCloseIsNotRepeated() async {
        let timedOut = AppleScriptChannel.channelResult(forAppleScriptExecution: .timedOut)
        #expect(!timedOut.isNotSent)
        let router = ChannelRouter()
        let keys = MockChannel(id: .cgEvent)
        await router.register(MockChannel(id: .appleScript, failWith: timedOut.message))
        await router.register(keys)
        let result = await router.route(operation: "project.close", params: ["saving": "no"])
        #expect(!result.isSuccess)
        #expect(await keys.executedOps.isEmpty)
    }

    /// The first statement of a script can act before a later one fails, so an error number alone
    /// never says that nothing was sent; only "not permitted" does.
    @Test("an AppleScript sent nothing only when it could not start or was not permitted")
    func undeliveredScriptSentNothing() {
        #expect(AppleScriptChannel.channelResult(forAppleScriptExecution: .spawnFailed("no osascript")).isNotSent)
        for (code, sent) in [("-1743", false), ("-600", true), ("-1708", true), ("-2753", true),
                             ("-1712", true), ("-128", true)] {
            let output = BoundedProcessRunner.Output(
                exitCode: 1, stdout: "", stderr: "execution error: Logic Pro got an error: x (\(code))",
                stdoutTruncated: false, stderrTruncated: false)
            #expect(AppleScriptChannel.channelResult(forAppleScriptExecution: .completed(output)).isNotSent == !sent,
                    "\(code)")
        }
    }

    @Test("a script that acted and then failed with -1708 is not followed by another route",
          arguments: ["project.save", "project.close"])
    func scriptThatActedThenFailedIsNotRepeated(operation: String) async {
        let failed = AppleScriptChannel.channelResult(forAppleScriptExecution: .completed(.init(
            exitCode: 1, stdout: "", stderr: "execution error: Logic Pro got an error: x (-1708)",
            stdoutTruncated: false, stderrTruncated: false)))
        let router = ChannelRouter()
        let keys = MockChannel(id: .cgEvent)
        await router.register(MockChannel(id: .appleScript, failWith: failed.message))
        await router.register(keys)
        #expect(!failed.isNotSent)
        #expect(!(await router.route(operation: operation).isSuccess))
        #expect(await keys.executedOps.isEmpty)
    }

    @Test("when no route sent anything, the answer says so")
    func allDeclinedSaysNothingWasSent() async throws {
        let router = ChannelRouter()
        await router.register(MockChannel(id: .mcu, notSent: HonestContract.encodeStateC(
            error: .trackStateUnreadable, hint: "no reading")))
        await router.register(MockChannel(id: .accessibility, notSent: "no such control"))
        let result = await router.route(operation: "track.set_mute")
        let body = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        let attempted = try #require(body["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(body["failed_channel"] as? String == "MCU")
        #expect(body["hint"] as? String == "no reading")
    }
}
