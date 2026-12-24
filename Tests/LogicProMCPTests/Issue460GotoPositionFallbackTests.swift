import Foundation
import Testing
@testable import LogicProMCP

// MARK: - Issue #460 — goto_position goes on after a lookup that sent nothing
//
// A real default-install workflow whose first action was `goto_position` failed while three
// usable channels sat behind an Accessibility element miss (Discussion #455). These tests lock
// both directions: a miss with nothing sent goes on, any other failure ends the request.

@Suite("Issue #460 — goto_position AX fallback")
struct Issue460GotoPositionFallbackTests {
    /// The regression: a ruler-element miss must not strand the usable channels after it.
    @Test("goto_position falls through to a later channel after AX element_not_found")
    func gotoPositionFallsThroughOnElementNotFound() async {
        let router = ChannelRouter()
        let ax = TerminalStateCChannel(
            id: .accessibility,
            envelope: HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "playhead position field not located in the visible Logic ruler",
                extras: ["element": "playhead_position"]
            ),
            reachedLogic: false
        )
        let mcu = MockChannel(id: .mcu)
        await router.register(ax)
        await router.register(mcu)

        let result = await router.route(operation: "transport.goto_position")

        #expect(result.isSuccess, "goto_position should fall through when the AX ruler lookup misses")
        #expect(await mcu.executedOps.map(\.0) == ["transport.goto_position"])
    }

    /// The gate must stay closed for anything that is not a pre-write miss,
    /// otherwise the allowlist degrades into blanket retry.
    @Test("a non-element_not_found terminal State C still stops the chain")
    func unrelatedTerminalErrorDoesNotResumeChain() async {
        let router = ChannelRouter()
        let ax = TerminalStateCChannel(
            id: .accessibility,
            envelope: HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "position out of range",
                extras: [:]
            )
        )
        let mcu = MockChannel(id: .mcu)
        await router.register(ax)
        await router.register(mcu)

        let result = await router.route(operation: "transport.goto_position")

        #expect(!result.isSuccess, "a rejected request must not be retried on another channel")
        let executed = await mcu.executedOps
        #expect(executed.isEmpty, "no later channel may run after a non-pre-write failure")
    }

    /// Each op is paired with a channel its own row lists after or before Accessibility, so a
    /// failure here means the walk broke, not that the candidate was wrong.
    @Test("existing transport ops still fall through after an AX element miss")
    func togglesStillFallThrough() async {
        let cases: [(operation: String, fallback: ChannelID)] = [
            ("transport.play", .mcu),
            ("transport.toggle_metronome", .midiKeyCommands),
            ("transport.stop", .mcu),
        ]
        for testCase in cases {
            let router = ChannelRouter()
            let ax = TerminalStateCChannel(
                id: .accessibility,
                envelope: HonestContract.encodeStateC(
                    error: .elementNotFound,
                    hint: "control not located",
                    extras: [:]
                ),
                reachedLogic: false
            )
            let fallback = MockChannel(id: testCase.fallback)
            await router.register(ax)
            await router.register(fallback)

            let result = await router.route(operation: testCase.operation)
            #expect(result.isSuccess, "\(testCase.operation) must still fall through")
            let executed = await fallback.executedOps
            #expect(executed.count == 1, "\(testCase.operation) must reach its fallback exactly once")
        }
    }
}
