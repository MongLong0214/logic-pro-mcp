import Foundation
import Testing
@testable import LogicProMCP

// #1692: bars up to the measured Logic 13 bound (12 hours of project time, bar 43201 at 240 bpm)
// are accepted by goto_bar, goto_position and record_sequence; one past it is refused before any write.

@Test func issue1692GotoBarAcceptsMeasuredUpperBound() async throws {
    #expect(TransportDispatcher.maxGotoBar == 43_201)
    let router = ChannelRouter()
    let ax = MockChannel(id: .accessibility)
    await router.register(ax)
    let result = await NavigateDispatcher.handle(
        command: "goto_bar", params: ["bar": .int(43_201)], router: router, cache: StateCache()
    )
    let isError = try #require(result.isError)
    #expect(!isError)
    let ops = await ax.executedOps
    #expect(ops.contains { $0.0 == "transport.goto_position" && $0.1["position"] == "43201.1.1.1" })
}

@Test func issue1692GotoBarRefusesPastUpperBound() async throws {
    let router = ChannelRouter()
    let ax = MockChannel(id: .accessibility)
    await router.register(ax)
    let result = await NavigateDispatcher.handle(
        command: "goto_bar", params: ["bar": .int(43_202)], router: router, cache: StateCache()
    )
    let isError = try #require(result.isError)
    #expect(isError)
    #expect(await ax.executedOps.isEmpty)
}

@Test func issue1692RecordSequenceRefusesBarPastUpperBound() async throws {
    let router = ChannelRouter()
    let ax = MockChannel(id: .accessibility)
    await router.register(ax)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let result = await TrackDispatcher.handle(
        command: "record_sequence",
        params: ["bar": .int(43_202), "notes": .string("60,0,200")],
        router: router, cache: cache
    )
    let isError = try #require(result.isError)
    #expect(isError)
    #expect(await ax.executedOps.isEmpty)
}

@Test func issue1692SMFWriterRefusesTickPastTwentyEightBits() throws {
    let note = SMFWriter.NoteEvent(pitch: 60, offsetTicks: 0, durationTicks: 96, velocity: 100, channel: 0)
    // bar 43201 in 4/4 fits an SMF delta; bar 999999 (what Logic read back as a 2-bar region) does not.
    _ = try SMFWriter.generate(events: [note], bar: 43_201, tempo: 240, timeSignature: (4, 4))
    #expect(throws: SMFWriterError.self) {
        _ = try SMFWriter.generate(events: [note], bar: 999_999, tempo: 120, timeSignature: (4, 4))
    }
}
