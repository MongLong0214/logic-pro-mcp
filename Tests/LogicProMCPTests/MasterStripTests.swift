import Foundation
import Testing
@testable import LogicProMCP

/// The Mixer strips as MCUChannel reads them. The ones in `moving` stand elsewhere once a move of the
/// master fader (pitch bend on channel 9) has been sent: where `landing` puts the position sent.
func masterStripReadback(
    _ transport: MockMCUTransport, strips: [String] = ["Audio 1", "Stereo Out", "Master"], moving: [String] = ["Master"],
    landing: @escaping @Sendable (UInt16) -> UInt16 = { $0 }
) -> MCUChannel.AXReadback {
    MCUChannel.AXReadback(readVolume: { _ in nil }, readPan: { _ in nil }, readStripFaders: {
        let sent = await transport.sentBytes.last { $0.first == 0xE8 }
            .map { Double(landing(UInt16($0[2]) << 7 | UInt16($0[1]))) / 16383.0 }
        return strips.map { name in
            sent != nil && moving.contains(name)
                ? .init(name: name, raw: Double(AXValueExtractors.logicMixerFaderRawStep(sent!)), level: "-6.0 dB") : .init(name: name, raw: 173, level: "0.0 dB")
        }
    })
}

/// Logic maps the MCU master fader to the Master strip, or to output 1-2 when a project has none.
@Suite("set_master_volume names the strip it moved")
struct MasterStripTests {
    /// Logic echoes every master move at the position sent.
    private func set(_ transport: MockMCUTransport, _ readback: MCUChannel.AXReadback?) async throws -> [String: Any] {
        let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback)
        let echoes = Task.detached(priority: .high) {
            while !Task.isCancelled {
                if let last = await transport.sentBytes.last(where: { $0.first == 0xE8 }) {
                    await channel.handleFeedback(.pitchBend(channel: 8, value: UInt16(last[2]) << 7 | UInt16(last[1])))
                }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        defer { echoes.cancel() }
        return try #require(sharedJSONObject(
            await channel.execute(operation: "mixer.set_master_volume", params: ["volume": "0.6"]).message))
    }

    @Test(arguments: [(["Audio 1", "Stereo Out", "Master"], "Master"), (["Audio 1", "Stereo Out"], "Stereo Out")])
    func theAnswerNamesTheStripThatMoved(_ strips: [String], _ moved: String) async throws {
        let transport = MockMCUTransport()
        let r = try await set(transport, masterStripReadback(transport, strips: strips, moving: [moved]))
        #expect(r["state"] as? String == "A")
        #expect(r["strip"] as? String == moved)
        #expect(r["level"] as? String == "-6.0 dB")
    }

    @Test(arguments: [[], ["Audio 1", "Master"]])
    func aStripThatCannotBeNamedIsNotStateA(_ moving: [String]) async throws {
        let transport = MockMCUTransport()
        let r = try await set(transport, masterStripReadback(transport, moving: moving))
        #expect(r["state"] as? String == "B")
        #expect(r["strip"] is NSNull)
        #expect(r["strips_moved"] as? [String] == moving)
    }

    @Test func nothingIsSentWhenTheStripsDoNotRead() async throws {
        let transport = MockMCUTransport()
        let r = try await set(transport, nil)
        #expect(r["state"] as? String == "C")
        let attempted = try #require(r["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(await transport.sentBytes.isEmpty)
    }

    @Test func ninthTrackEchoDoesNotConfirmAMasterWrite() async throws {
        let cache = StateCache()
        let transport = MockMCUTransport()
        let channel = MCUChannel(transport: transport, cache: cache, axReadback: masterStripReadback(transport))
        // Bank 1, strip 0: the ninth track (index 8).
        let parser = MCUFeedbackParser(cache: cache)
        await parser.setBankOffsetProvider { 1 }
        let raw = UInt16(0.5 * 16383.0)
        let echoes = Task.detached(priority: .high) {
            while !Task.isCancelled {
                await parser.handle(.pitchBend(channel: 0, value: raw))
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        defer { echoes.cancel() }

        let result = await channel.execute(operation: "mixer.set_master_volume", params: ["volume": "0.5"])

        let body = try #require(sharedJSONObject(result.message))
        #expect(body["state"] as? String == "B", "another track's echo says nothing about the master")
        #expect(body["observed"] is NSNull)
        #expect(await cache.getFaderEchoSnapshot(strip: 8).updatedAt != nil, "the ninth track did echo")
    }

    @Test func masterEchoDoesNotOverwriteTheNinthTracksVolume() async throws {
        let cache = StateCache()
        await cache.updateFader(strip: 8, volume: 0.25)

        await MCUFeedbackParser(cache: cache).handle(.pitchBend(channel: 8, value: 16383))

        #expect(await cache.getFaderEchoSnapshot(strip: 8).volume == 0.25)
        #expect(await cache.getMasterFaderEchoSnapshot().volume == 1.0)
    }

    /// Sends each master write to `echo` and feeds its answer back as Logic's channel 8 echo.
    private func setMaster(
        _ value: Double, landing: (@Sendable (UInt16) -> UInt16)? = nil, echo: @escaping @Sendable (UInt16) -> UInt16
    ) async throws -> (body: [String: Any], sends: Int) {
        let transport = MockMCUTransport()
        let channel = MCUChannel(transport: transport, cache: StateCache(),
                                 axReadback: masterStripReadback(transport, landing: landing ?? echo))
        let echoes = Task.detached(priority: .high) {
            while !Task.isCancelled {
                if let last = await transport.sentBytes.last(where: { $0.count == 3 && $0[0] == 0xE8 }) {
                    await channel.handleFeedback(.pitchBend(channel: 8, value: echo(UInt16(last[2]) << 7 | UInt16(last[1]))))
                }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        defer { echoes.cancel() }
        let result = await channel.execute(operation: "mixer.set_master_volume", params: ["volume": "\(value)"])
        let sends = await transport.sentBytes.filter { $0.first == 0xE8 }.count
        return (try #require(sharedJSONObject(result.message)), sends)
    }

    /// Two echoes Logic 13.0 sent on 2026-12-22, on v3.22.1 and on this branch alike.
    @Test(arguments: [(0.7, 11447), (0.4, 6546)] as [(Double, UInt16)])
    func logicsOwnGridEchoConfirmsTheMaster(value: Double, echo: UInt16) async throws {
        let outcome = try await setMaster(value) { _ in echo }
        #expect(outcome.body["state"] as? String == "A")
        #expect(outcome.sends == 1)
    }

    @Test func aMasterThatLandsAStepShortIsMovedAgain() async throws {
        // Two raw steps short, whatever is sent.
        let outcome = try await setMaster(0.7) { $0 - 90 }
        #expect(outcome.body["state"] as? String == "A")
        #expect(outcome.sends > 1)
    }

    /// Logic 13.0, 2026-12-23: 0.75789 was echoed as the 0.0 dB step while the Master strip stood one
    /// step lower, at -0.1 dB. The strip decides, and the write is moved up to it.
    @Test func anEchoOfTheTargetDoesNotHideAStripThatStandsAStepLower() async throws {
        let short: @Sendable (UInt16) -> UInt16 = { $0 - 45 }
        let corrected = try await setMaster(0.75789, landing: short) { $0 }
        #expect(corrected.body["state"] as? String == "A")
        #expect(corrected.sends > 1)
        let stuck = try await setMaster(0.75789, landing: { _ in 12_360 }) { _ in 12_416 }
        #expect(stuck.body["state"] as? String == "B")
        #expect(stuck.body["reason"] as? String == "readback_mismatch")
    }

    @Test func aMasterEchoFarFromTheRequestIsAMismatch() async throws {
        let outcome = try await setMaster(0.7) { _ in 4000 }
        #expect(outcome.body["state"] as? String == "B")
        #expect(outcome.body["reason"] as? String == "readback_mismatch")
        #expect(outcome.sends == 1)
    }
}
