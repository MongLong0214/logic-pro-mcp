import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// It selected the track and sent a controller without knowing whether a Scripter was there.
@Test func testSetPluginParamSendsNothingAndPointsToTheVerifiedOperation() async throws {
    let router = ChannelRouter()
    let mcu = VerifiedSelectMockChannel(id: .mcu)
    let scripter = MockChannel(id: .scripter)
    await router.register(mcu)
    await router.register(scripter)

    let result = await MixerDispatcher.handle(
        command: "set_plugin_param",
        params: ["track": .int(4), "insert": .int(0), "param": .int(5), "value": .double(0.75)],
        router: router, cache: StateCache(), verifiedGate: VerifiedOpGate()
    )

    let isError = try #require(result.isError)
    #expect(isError)
    let hint = try #require(sharedJSONObject(sharedToolText(result))?["hint"] as? String)
    #expect(hint.contains("set_param_verified"))
    #expect(await mcu.executedOps.isEmpty)
    #expect(await scripter.executedOps.isEmpty)
}
