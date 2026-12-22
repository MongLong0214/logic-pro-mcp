@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// The Mixer strips as MCUChannel reads them; the last `masters` of them are Logic's Master strips, at
/// `start` of 233 until a move of the master fader (pitch bend on channel 9) has been sent. Then the
/// Master stands where `landing` puts the position sent, and so does every strip in `alsoMoving`.
func masterStripReadback(
    _ transport: MockMCUTransport, strips: [String] = ["Audio 1", "Stereo Out", "Master"], masters: Int = 1,
    start: Double = 173, moves: Bool = true, alsoMoving: [String] = [],
    landing: @escaping @Sendable (UInt16) -> UInt16 = { $0 }
) -> MCUChannel.AXReadback {
    MCUChannel.AXReadback(readVolume: { _ in nil }, readPan: { _ in nil }, readStripFaders: {
        let sent = await transport.sentBytes.last { $0.first == 0xE8 }
            .map { Double(AXValueExtractors.logicMixerFaderRawStep(Double(landing(UInt16($0[2]) << 7 | UInt16($0[1]))) / 16383.0)) }
        return strips.enumerated().map { index, name in
            let isMaster = index >= strips.count - masters
            let raw = (isMaster && moves) || alsoMoving.contains(name) ? sent ?? start : start
            return .init(name: name, raw: raw, level: "raw \(Int(raw))", isMaster: isMaster)
        }
    })
}

@Suite("set_master_volume moves Logic's Master strip and no other")
struct MasterStripTests {
    /// Logic echoes every master move at the position sent, unless `echoes` is off.
    private func set(
        _ transport: MockMCUTransport, _ readback: MCUChannel.AXReadback?, volume: String = "0.6", echoes: Bool = true
    ) async throws -> [String: Any] {
        let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback)
        let feedback = Task.detached(priority: .high) {
            while !Task.isCancelled, echoes {
                if let last = await transport.sentBytes.last(where: { $0.first == 0xE8 }) {
                    await channel.handleFeedback(.pitchBend(channel: 8, value: UInt16(last[2]) << 7 | UInt16(last[1])))
                }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        defer { feedback.cancel() }
        return try #require(sharedJSONObject(
            await channel.execute(operation: "mixer.set_master_volume", params: ["volume": volume]).message))
    }

    /// Also with a track named Master beside the real one.
    @Test(arguments: [["Audio 1", "Stereo Out", "Master"], ["Master", "Stereo Out", "Master"]])
    func theMasterStripIsMovedAndNamed(_ strips: [String]) async throws {
        let transport = MockMCUTransport()
        let r = try await set(transport, masterStripReadback(transport, strips: strips))
        #expect(r["state"] as? String == "A")
        #expect(r["strip"] as? String == "Master")
        #expect(r["level"] as? String == "raw 113")
        #expect(r["strips_moved"] as? [String] == ["Master"])
        #expect(await transport.sentBytes.count == 1)
    }

    @Test func aMasterThatAlreadyStandsThereIsStateAWithNothingSent() async throws {
        let transport = MockMCUTransport()
        let r = try await set(transport, masterStripReadback(transport, strips: ["Master", "Master"]), volume: "0.75789")
        #expect(r["state"] as? String == "A")
        #expect(r["level"] as? String == "raw 173")
        let attempted = try #require(r["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(await transport.sentBytes.isEmpty)
    }

    /// Hidden by the view or the filter, not in the project, or two of them: a track named Master is no stand-in.
    @Test(arguments: [(["Audio 1", "Stereo Out"], 0), (["Master", "Stereo Out"], 0), (["Master", "Master"], 2)])
    func anUnsettledMasterIsRefusedWithNothingSent(_ strips: [String], _ masters: Int) async throws {
        let transport = MockMCUTransport()
        let r = try await set(transport, masterStripReadback(transport, strips: strips, masters: masters))
        #expect(r["state"] as? String == "C")
        let attempted = try #require(r["write_attempted"] as? Bool)
        #expect(!attempted)
        let hint = try #require(r["hint"] as? String)
        #expect(hint.contains("Master/VCA filter"))
        #expect(await transport.sentBytes.isEmpty)
    }

    @Test(arguments: [(false, [], []), (true, ["Audio 1"], ["Audio 1", "Master"]), (false, ["Audio 1"], ["Audio 1"])]
        as [(Bool, [String], [String])])
    func anotherStripMovingOrTheMasterStandingStillIsNotStateA(_ moves: Bool, _ others: [String], _ moved: [String]) async throws {
        let transport = MockMCUTransport()
        let r = try await set(transport, masterStripReadback(transport, moves: moves, alsoMoving: others))
        #expect(r["state"] as? String == "B")
        #expect(r["strips_moved"] as? [String] == moved)
    }

    @Test(arguments: [true, false])
    func withoutLogicsEchoOneMessageIsSentAndTheStripIsReported(_ moves: Bool) async throws {
        let transport = MockMCUTransport()
        // One step short: a landing that would be corrected if Logic had answered.
        let r = try await set(transport, masterStripReadback(transport, moves: moves, landing: { $0 - 90 }), echoes: false)
        #expect(r["state"] as? String == "B")
        let reason = try #require(r["reason"] as? String)
        #expect(reason.hasPrefix("echo_timeout_"))
        #expect(r["strips_moved"] as? [String] == (moves ? ["Master"] : []))
        #expect(r["level"] as? String == (moves ? "raw 112" : "raw 173"))
        #expect(await transport.sentBytes.count == 1)
    }

    @Test func theMasterStripIsKnownByItsDimButtonNotByItsName() {
        let b = FakeAXRuntimeBuilder()
        var id = 92_000
        func make(_ role: String, _ text: String) -> AXUIElement {
            id += 1
            let element = b.element(id)
            b.setRole(element, role)
            b.setAttribute(element, kAXDescriptionAttribute as String, text)
            return element
        }
        /// A strip whose name field reads Master.
        func isMaster(sliders: [String], buttons: [String]) -> Bool {
            let strip = make(kAXLayoutItemRole as String, "Master"), name = make(kAXTextFieldRole as String, "name")
            b.setAttribute(name, kAXValueAttribute as String, "Master")
            b.setChildren(strip, [name] + sliders.map { make(kAXSliderRole as String, $0) }
                + buttons.map { make(kAXButtonRole as String, $0) })
            return AXLogicProElements.isMasterStrip(strip, runtime: b.makeAXRuntime())
        }
        for dim in ["dim", "ディム", "dimmen", "atenuar", "diminuição", "衰减", "變暗"] {
            #expect(isMaster(sliders: ["volume fader"], buttons: ["mute", dim]))
        }
        #expect(!isMaster(sliders: ["volume fader", "pan"], buttons: ["mute", "solo", "Stereo Out"]), "a track")
        #expect(!isMaster(sliders: ["volume fader", "pan"], buttons: ["mute", "solo", "dim"]), "a track whose output is labelled dim")
        #expect(!isMaster(sliders: ["volume fader"], buttons: ["mute", "solo"]), "a VCA")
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
        _ value: Double, start: Double = 200, landing: (@Sendable (UInt16) -> UInt16)? = nil, echo: @escaping @Sendable (UInt16) -> UInt16
    ) async throws -> (body: [String: Any], sends: Int) {
        let transport = MockMCUTransport()
        let channel = MCUChannel(transport: transport, cache: StateCache(),
                                 axReadback: masterStripReadback(transport, start: start, landing: landing ?? echo))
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
        let corrected = try await setMaster(0.75789, start: 113, landing: short) { $0 }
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
