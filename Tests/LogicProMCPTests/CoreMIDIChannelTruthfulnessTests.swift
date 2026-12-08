import CoreMIDI
import Testing
@testable import LogicProMCP

enum MockCoreMIDIHarnessError: Error, Sendable {
    case startFailed
    case createPortFailed
    case sendFailed
}

actor MockCoreMIDIEngine: CoreMIDIEngineProtocol {
    enum Message: Equatable, Sendable {
        case noteOn(channel: UInt8, note: UInt8, velocity: UInt8)
        case noteOff(channel: UInt8, note: UInt8, velocity: UInt8)
        case cc(channel: UInt8, controller: UInt8, value: UInt8)
        case programChange(channel: UInt8, program: UInt8)
        case pitchBend(channel: UInt8, value: UInt16)
        case aftertouch(channel: UInt8, pressure: UInt8)
    }

    enum SendFailureMode: Sendable {
        case all
        case noteOff
        case partialSequence
        case sysex
    }

    var sysexMessages: [[UInt8]] = []
    var shortMessages: [Message] = []
    var active: Bool
    var startCount = 0
    var stopCount = 0
    var noteOnAttempts = 0
    var noteOffAttempts = 0
    let startFailure: MockCoreMIDIHarnessError?
    let sendFailure: MockCoreMIDIHarnessError?
    let sendFailureMode: SendFailureMode

    init(
        active: Bool = true,
        startFailure: MockCoreMIDIHarnessError? = nil,
        sendFailure: MockCoreMIDIHarnessError? = nil,
        sendFailureMode: SendFailureMode = .all
    ) {
        self.active = active
        self.startFailure = startFailure
        self.sendFailure = sendFailure
        self.sendFailureMode = sendFailureMode
    }

    func start() throws {
        startCount += 1
        if let startFailure {
            throw startFailure
        }
        active = true
    }

    func stop() {
        stopCount += 1
        active = false
    }

    var isActive: Bool { active }
    func sendNoteOn(channel: UInt8, note: UInt8, velocity: UInt8) throws {
        noteOnAttempts += 1
        try failIfNeeded(.noteOn(channel: channel, note: note, velocity: velocity))
        shortMessages.append(.noteOn(channel: channel, note: note, velocity: velocity))
    }

    func sendNoteOff(channel: UInt8, note: UInt8, velocity: UInt8) throws {
        noteOffAttempts += 1
        try failIfNeeded(.noteOff(channel: channel, note: note, velocity: velocity))
        shortMessages.append(.noteOff(channel: channel, note: note, velocity: velocity))
    }

    func sendCC(channel: UInt8, controller: UInt8, value: UInt8) throws {
        try failIfNeeded(.cc(channel: channel, controller: controller, value: value))
        shortMessages.append(.cc(channel: channel, controller: controller, value: value))
    }

    func sendProgramChange(channel: UInt8, program: UInt8) throws {
        try failIfNeeded(.programChange(channel: channel, program: program))
        shortMessages.append(.programChange(channel: channel, program: program))
    }

    func sendPitchBend(channel: UInt8, value: UInt16) throws {
        try failIfNeeded(.pitchBend(channel: channel, value: value))
        shortMessages.append(.pitchBend(channel: channel, value: value))
    }

    func sendAftertouch(channel: UInt8, pressure: UInt8) throws {
        try failIfNeeded(.aftertouch(channel: channel, pressure: pressure))
        shortMessages.append(.aftertouch(channel: channel, pressure: pressure))
    }

    func sendSysEx(_ bytes: [UInt8]) throws {
        try failIfNeeded(.sysex)
        sysexMessages.append(bytes)
    }

    private func failIfNeeded(_ message: MessageOrSysEx) throws {
        guard let sendFailure else { return }
        switch (sendFailureMode, message) {
        case (.all, _), (.noteOff, .message(.noteOff(_, _, _))), (.sysex, .sysex):
            throw sendFailure
        case (.partialSequence, .message(.noteOn(_, _, _))) where noteOnAttempts == 2:
            throw sendFailure
        case (.partialSequence, .message(.noteOff(_, _, _))):
            throw sendFailure
        default:
            return
        }
    }

    private enum MessageOrSysEx {
        case message(Message)
        case sysex

        static func noteOn(channel: UInt8, note: UInt8, velocity: UInt8) -> MessageOrSysEx {
            .message(.noteOn(channel: channel, note: note, velocity: velocity))
        }

        static func noteOff(channel: UInt8, note: UInt8, velocity: UInt8) -> MessageOrSysEx {
            .message(.noteOff(channel: channel, note: note, velocity: velocity))
        }

        static func cc(channel: UInt8, controller: UInt8, value: UInt8) -> MessageOrSysEx {
            .message(.cc(channel: channel, controller: controller, value: value))
        }

        static func programChange(channel: UInt8, program: UInt8) -> MessageOrSysEx {
            .message(.programChange(channel: channel, program: program))
        }

        static func pitchBend(channel: UInt8, value: UInt16) -> MessageOrSysEx {
            .message(.pitchBend(channel: channel, value: value))
        }

        static func aftertouch(channel: UInt8, pressure: UInt8) -> MessageOrSysEx {
            .message(.aftertouch(channel: channel, pressure: pressure))
        }
    }
}

actor MockVirtualPortManager: VirtualPortManaging {
    var createdNames: [String] = []
    let failure: MockCoreMIDIHarnessError?

    init(failure: MockCoreMIDIHarnessError? = nil) {
        self.failure = failure
    }

    func createSendOnlyPort(name: String) throws -> MIDIPortManager.MIDIPortPair {
        if let failure {
            throw failure
        }
        createdNames.append(name)
        return .init(name: name, source: 1, destination: nil)
    }

    func createBidirectionalPort(
        name: String,
        onReceive: @escaping @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
    ) throws -> MIDIPortManager.MIDIPortPair {
        createdNames.append(name)
        return .init(name: name, source: 1, destination: 2)
    }
}

private func coreMIDIHCObject(_ result: ChannelResult) throws -> [String: Any] {
    try #require(sharedJSONObject(result.message))
}

private func expectCoreMIDIStateB(
    _ result: ChannelResult,
    operation: String,
    legacyMessage: String
) throws -> [String: Any] {
    #expect(result.isSuccess)
    let object = try coreMIDIHCObject(result)
    let success = try #require(object["success"] as? Bool)
    let verified = try #require(object["verified"] as? Bool)
    #expect(success)
    #expect(!verified)
    #expect(object["state"] as? String == "B")
    #expect(object["reason"] as? String == "send_only_no_readback")
    #expect(object["operation"] as? String == operation)
    #expect(object["legacy_message"] as? String == legacyMessage)
    return object
}

@Test func coreMIDI_sendNote_success_returns_stateB_envelope() async throws {
    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine())

    let result = await channel.execute(
        operation: "midi.send_note",
        params: ["note": "60", "channel": "2", "velocity": "90", "duration_ms": "1"]
    )

    _ = try expectCoreMIDIStateB(
        result,
        operation: "midi.send_note",
        legacyMessage: "Note 60 on ch 2 vel 90 dur 1ms"
    )
}

@Test func coreMIDI_sendOnly_successes_return_stateB_envelopes() async throws {
    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine())
    let cases: [(operation: String, params: [String: String], legacyMessage: String)] = [
        ("transport.play", [:], "MMC play sent"),
        ("transport.stop", [:], "MMC stop sent"),
        ("transport.pause", [:], "MMC pause sent"),
        ("transport.record_strobe", [:], "MMC record strobe sent"),
        ("transport.record_exit", [:], "MMC record exit sent"),
        (
            "transport.locate",
            ["hours": "1", "minutes": "2", "seconds": "3", "frames": "4", "subframes": "5"],
            "MMC locate sent to 1:2:3:4.5"
        ),
        ("midi.note_on", ["note": "61", "channel": "1", "velocity": "91"], "Note on 61 ch 1 vel 91"),
        ("midi.note_off", ["note": "61", "channel": "1"], "Note off 61 ch 1"),
        ("midi.send_cc", ["controller": "74", "value": "80", "channel": "3"], "CC 74=80 on ch 3"),
        ("midi.send_program_change", ["program": "11", "channel": "5"], "Program change 11 on ch 5"),
        ("midi.send_pitch_bend", ["value": "0", "channel": "6"], "Pitch bend 0 on ch 6"),
        ("midi.send_aftertouch", ["value": "71", "channel": "9"], "Aftertouch 71 on ch 9"),
        ("midi.send_sysex", ["bytes": "F0 7F 7F 06 02 F7"], "SysEx sent (6 bytes)"),
        ("midi.send_chord", ["notes": "60,64,67", "velocity": "88", "channel": "3", "duration_ms": "1"], "Chord sent: 3 notes"),
        ("midi.play_sequence", ["notes": "60,0,1,100,1"], "Sequence sent: 1 events"),
        ("midi.step_input", ["note": "62", "duration": "1"], "Step input: note 62, duration 1ms"),
        ("transport.record", [:], "MMC record strobe"),
        ("mmc.play", [:], "MMC play"),
        ("mmc.stop", [:], "MMC stop"),
        ("mmc.record_strobe", [:], "MMC record strobe"),
        ("mmc.record_exit", [:], "MMC record exit"),
        ("mmc.locate", ["time": "06:07:08:09"], "MMC locate sent to 06:07:08:09"),
        ("mmc.pause", [:], "MMC pause"),
    ]

    for testCase in cases {
        let result = await channel.execute(operation: testCase.operation, params: testCase.params)
        _ = try expectCoreMIDIStateB(
            result,
            operation: testCase.operation,
            legacyMessage: testCase.legacyMessage
        )
    }
}

@Test func stateB_extras_preserve_legacy_info() async throws {
    let manager = MockVirtualPortManager()
    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine(), portManager: manager)

    let sysex = await channel.execute(
        operation: "midi.send_sysex",
        params: ["bytes": "F0 7F 7F 06 02 F7"]
    )
    let sysexObject = try expectCoreMIDIStateB(
        sysex,
        operation: "midi.send_sysex",
        legacyMessage: "SysEx sent (6 bytes)"
    )
    #expect(sysexObject["byte_count"] as? Int == 6)

    let port = await channel.execute(
        operation: "midi.create_virtual_port",
        params: ["name": "Session-Port"]
    )
    let portObject = try expectCoreMIDIStateB(
        port,
        operation: "midi.create_virtual_port",
        legacyMessage: "Virtual port 'Session-Port' ready"
    )
    #expect(portObject["port_name"] as? String == "Session-Port")
}

@Test func testCoreMIDIChannelMMCLocateSendsSysExForTimecode() async {
    let engine = MockCoreMIDIEngine()
    let channel = CoreMIDIChannel(engine: engine)

    let result = await channel.execute(
        operation: "mmc.locate",
        params: ["time": "01:02:03:04"]
    )

    #expect(result.isSuccess)
    let sent = await engine.sysexMessages
    #expect(sent.count == 1)
    #expect(sent[0] == MMCCommands.locate(hours: 1, minutes: 2, seconds: 3, frames: 4))
}

@Test func testCoreMIDIChannelGotoPositionReturnsExplicitError() async {
    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine())
    let result = await channel.execute(
        operation: "transport.goto_position",
        params: ["position": "12.1.1.1"]
    )

    #expect(!result.isSuccess)
    #expect(result.message.contains("cannot position the playhead directly"))
}

@Test func testCoreMIDIChannelCreateVirtualPortUsesPortManager() async {
    let manager = MockVirtualPortManager()
    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine(), portManager: manager)

    let result = await channel.execute(
        operation: "midi.create_virtual_port",
        params: ["name": "Session-Port"]
    )

    #expect(result.isSuccess)
    let names = await manager.createdNames
    #expect(names == ["Session-Port"])
}

@Test func testCoreMIDIChannelCreateVirtualPortModeConflictReturnsStateC() async throws {
    let harness = MIDIPortRuntimeHarness()
    let manager = MIDIPortManager(runtime: harness.runtime())
    try await manager.start()
    _ = try await manager.createBidirectionalPort(name: "Session-Port") { _, _ in }

    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine(), portManager: manager)
    let result = await channel.execute(
        operation: "midi.create_virtual_port",
        params: ["name": "Session-Port"]
    )

    await manager.stop()

    #expect(!result.isSuccess)
    let object = try coreMIDIHCObject(result)
    let v1 = try #require(object["success"] as? Bool)
    #expect(!v1)
    #expect(object["state"] as? String == "C")
    #expect(object["error"] as? String == "port_unavailable")
    #expect(object["port_name"] as? String == "Session-Port")
    #expect(object["existing_mode"] as? String == "bidirectional")
    #expect(object["requested_mode"] as? String == "send_only")
    let v2 = try #require((object["hint"] as? String)?.contains("collides with an existing port of a different mode"))
    #expect(v2)
}

@Test func testCoreMIDIChannelCreateVirtualPortErrorsWithoutManager() async {
    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine())
    let result = await channel.execute(
        operation: "midi.create_virtual_port",
        params: ["name": "Session-Port"]
    )

    #expect(!result.isSuccess)
    #expect(result.message.contains("unavailable"))
}

@Test func testCoreMIDIChannelTransportAndMMCAliasesSendExpectedSysEx() async {
    let engine = MockCoreMIDIEngine()
    let channel = CoreMIDIChannel(engine: engine)

    let operations: [(String, [String: String], [UInt8])] = [
        ("transport.play", [:], MMCCommands.play()),
        ("transport.stop", [:], MMCCommands.stop()),
        ("transport.pause", [:], MMCCommands.pause()),
        ("transport.record_strobe", [:], MMCCommands.recordStrobe()),
        ("transport.record_exit", [:], MMCCommands.recordExit()),
        ("transport.record", [:], MMCCommands.recordStrobe()),
        ("mmc.play", [:], MMCCommands.play()),
        ("mmc.stop", [:], MMCCommands.stop()),
        ("mmc.record_strobe", [:], MMCCommands.recordStrobe()),
        ("mmc.record_exit", [:], MMCCommands.recordExit()),
        ("mmc.pause", [:], MMCCommands.pause()),
    ]

    for (operation, params, expectedBytes) in operations {
        let result = await channel.execute(operation: operation, params: params)
        #expect(result.isSuccess)
        let sentMessages = await engine.sysexMessages
        #expect(sentMessages.last == expectedBytes)
    }

    let sentMessages = await engine.sysexMessages
    #expect(sentMessages == operations.map(\.2))
}

@Test func testCoreMIDIChannelLocateVariantsValidateAndEncode() async {
    let engine = MockCoreMIDIEngine()
    let channel = CoreMIDIChannel(engine: engine)

    let transportLocate = await channel.execute(
        operation: "transport.locate",
        params: [
            "hours": "1",
            "minutes": "2",
            "seconds": "3",
            "frames": "4",
            "subframes": "5",
        ]
    )
    #expect(transportLocate.isSuccess)

    let mmcLocate = await channel.execute(
        operation: "mmc.locate",
        params: ["time": "06:07:08:09"]
    )
    #expect(mmcLocate.isSuccess)

    let missingTransportParts = await channel.execute(
        operation: "transport.locate",
        params: ["hours": "1"]
    )
    #expect(!missingTransportParts.isSuccess)
    #expect(missingTransportParts.message.contains("requires hours"))

    let invalidMMCTime = await channel.execute(
        operation: "mmc.locate",
        params: ["time": "06:07:08"]
    )
    #expect(!invalidMMCTime.isSuccess)
    #expect(invalidMMCTime.message.contains("HH:MM:SS:FF"))

    let sentMessages = await engine.sysexMessages
    #expect(sentMessages == [
        MMCCommands.locate(hours: 1, minutes: 2, seconds: 3, frames: 4, subframes: 5),
        MMCCommands.locate(hours: 6, minutes: 7, seconds: 8, frames: 9),
    ])
}

@Test func testCoreMIDIChannelRoutesNoteControllerAndPressureOperations() async {
    let engine = MockCoreMIDIEngine()
    let channel = CoreMIDIChannel(engine: engine)

    let operations: [(String, [String: String])] = [
        ("midi.send_note", ["note": "60", "channel": "2", "velocity": "90", "duration_ms": "1"]),
        ("midi.note_on", ["note": "61", "channel": "1", "velocity": "91"]),
        ("midi.note_off", ["note": "61", "channel": "1"]),
        ("midi.send_cc", ["controller": "74", "value": "80", "channel": "3"]),
        ("midi.program_change", ["program": "10", "channel": "4"]),
        ("midi.send_program_change", ["program": "11", "channel": "5"]),
        ("midi.send_pitch_bend", ["value": "0", "channel": "6"]),
        ("midi.pitch_bend", ["value": "16383", "channel": "7"]),
        ("midi.aftertouch", ["pressure": "70", "channel": "8"]),
        ("midi.send_aftertouch", ["value": "71", "channel": "9"]),
    ]

    for (operation, params) in operations {
        let result = await channel.execute(operation: operation, params: params)
        #expect(result.isSuccess)
    }

    let messages = await engine.shortMessages
    #expect(messages == [
        .noteOn(channel: 2, note: 60, velocity: 90),
        .noteOff(channel: 2, note: 60, velocity: 0),
        .noteOn(channel: 1, note: 61, velocity: 91),
        .noteOff(channel: 1, note: 61, velocity: 0),
        .cc(channel: 3, controller: 74, value: 80),
        .programChange(channel: 4, program: 10),
        .programChange(channel: 5, program: 11),
        .pitchBend(channel: 6, value: 0),
        .pitchBend(channel: 7, value: 16_383),
        .aftertouch(channel: 8, pressure: 70),
        .aftertouch(channel: 9, pressure: 71),
    ])
}

@Test func testCoreMIDIChannelSendFailureReturnsStateC() async {
    let engine = MockCoreMIDIEngine(sendFailure: .sendFailed)
    let channel = CoreMIDIChannel(engine: engine)

    let result = await channel.execute(
        operation: "midi.send_cc",
        params: ["controller": "74", "value": "80", "channel": "3"]
    )

    #expect(!result.isSuccess)
    #expect(result.message.contains("\"error\":\"ax_write_failed\""))
    #expect(result.message.contains("\"operation\":\"midi.send_cc\""))
    #expect(await engine.shortMessages.isEmpty)
}

@Test func testCoreMIDIChannelPlaySequenceNoteOffFailureReturnsStateC() async throws {
    let engine = MockCoreMIDIEngine(
        sendFailure: .sendFailed,
        sendFailureMode: .noteOff
    )
    let channel = CoreMIDIChannel(engine: engine)

    let result = await channel.execute(
        operation: "midi.play_sequence",
        params: ["notes": "60,0,1,100,1"]
    )

    #expect(!result.isSuccess)
    let object = try coreMIDIHCObject(result)
    #expect(object["error"] as? String == "ax_write_failed")
    #expect(object["operation"] as? String == "midi.play_sequence")
    #expect(object["phase"] as? String == "note_off")
    #expect(try #require(object["write_attempted"] as? Bool))
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(try #require(object["fallback_unsafe"] as? Bool))
    #expect(try #require(object["terminal"] as? Bool))
    #expect(object["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(object["human_intervention_required"] as? Bool)))
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    #expect(object["note_on_count_sent"] as? Int == 1)
    #expect(object["failed_note_off_count"] as? Int == 1)
    #expect(try #require(object["note_cleanup_attempted"] as? Bool))
    #expect(object["note_cleanup_status"] as? String == "send_failed")
    #expect(object["note_cleanup_send_failures"] as? Int == 2)
    #expect(HonestContract.isFallbackUnsafeStateC(result.message))
    #expect(await engine.noteOffAttempts == 2)
    #expect(await engine.shortMessages == [
        .noteOn(channel: 0, note: 60, velocity: 100),
    ])
}

@Test func testCoreMIDIChannelPlaySequencePartialNoteOnFailureTerminatesAfterCleanup() async throws {
    let engine = MockCoreMIDIEngine(
        sendFailure: .sendFailed,
        sendFailureMode: .partialSequence
    )
    let channel = CoreMIDIChannel(engine: engine)

    let result = await channel.execute(
        operation: "midi.play_sequence",
        params: ["notes": "60,0,1,100,1;64,0,1,100,1"]
    )

    #expect(!result.isSuccess)
    let object = try coreMIDIHCObject(result)
    #expect(object["error"] as? String == "ax_write_failed")
    #expect(object["phase"] as? String == "note_on")
    #expect(try #require(object["note_on_failed"] as? Bool))
    #expect(object["note_on_count_requested"] as? Int == 2)
    #expect(object["note_on_count_sent"] as? Int == 1)
    #expect(object["failed_note_off_count"] as? Int == 1)
    #expect(object["note_cleanup_status"] as? String == "send_failed")
    #expect(object["note_cleanup_send_failures"] as? Int == 2)
    #expect(try #require(object["terminal"] as? Bool))
    #expect(try #require(object["fallback_unsafe"] as? Bool))
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(HonestContract.isFallbackUnsafeStateC(result.message))
    #expect(await engine.noteOnAttempts == 2)
    #expect(await engine.noteOffAttempts == 2)
    #expect(await engine.shortMessages == [
        .noteOn(channel: 0, note: 60, velocity: 100),
    ])
}

@Test func testCoreMIDIChannelPitchBendUsesAbsolute14BitValues() async {
    let engine = MockCoreMIDIEngine()
    let channel = CoreMIDIChannel(engine: engine)

    let center = await channel.execute(
        operation: "midi.send_pitch_bend",
        params: ["value": "8192", "channel": "2"]
    )
    let expressive = await channel.execute(
        operation: "midi.pitch_bend",
        params: ["value": "12345", "channel": "3"]
    )
    let negative = await channel.execute(
        operation: "midi.send_pitch_bend",
        params: ["value": "-1", "channel": "4"]
    )
    let overflow = await channel.execute(
        operation: "midi.pitch_bend",
        params: ["value": "16384", "channel": "5"]
    )

    #expect(center.isSuccess)
    #expect(expressive.isSuccess)
    #expect(!negative.isSuccess)
    #expect(!overflow.isSuccess)
    #expect(await engine.shortMessages == [
        .pitchBend(channel: 2, value: 8192),
        .pitchBend(channel: 3, value: 12345),
    ])
}

@Test func testCoreMIDIChannelRoutesChordStepInputSysExAndStateQueries() async {
    let engine = MockCoreMIDIEngine()
    let channel = CoreMIDIChannel(engine: engine)

    let chord = await channel.execute(
        operation: "midi.send_chord",
        params: ["notes": "60, 64,67", "velocity": "88", "channel": "3", "duration_ms": "1"]
    )
    #expect(chord.isSuccess)

    let stepInput = await channel.execute(
        operation: "midi.step_input",
        params: ["note": "62", "duration": "1/8"]
    )
    #expect(stepInput.isSuccess)
    #expect(stepInput.message.contains("125ms"))

    let sysex = await channel.execute(
        operation: "midi.send_sysex",
        params: ["bytes": "F0 7F 7F 06 02 F7"]
    )
    #expect(sysex.isSuccess)

    let listPorts = await channel.execute(operation: "midi.list_ports", params: [:])
    #expect(listPorts.isSuccess)
    #expect(listPorts.message.contains("\"sources\""))
    #expect(listPorts.message.contains("\"destinations\""))

    let inputState = await channel.execute(operation: "midi.get_input_state", params: [:])
    #expect(inputState.isSuccess)
    #expect(inputState.message.contains("\"active\":true"))

    let messages = await engine.shortMessages
    #expect(messages == [
        .noteOn(channel: 3, note: 60, velocity: 88),
        .noteOn(channel: 3, note: 64, velocity: 88),
        .noteOn(channel: 3, note: 67, velocity: 88),
        .noteOff(channel: 3, note: 60, velocity: 0),
        .noteOff(channel: 3, note: 64, velocity: 0),
        .noteOff(channel: 3, note: 67, velocity: 0),
        .noteOn(channel: 0, note: 62, velocity: 80),
        .noteOff(channel: 0, note: 62, velocity: 0),
    ])

    let sentMessages = await engine.sysexMessages
    #expect(sentMessages == [[0xF0, 0x7F, 0x7F, 0x06, 0x02, 0xF7]])
}

@Test func testCoreMIDIChannelRejectsInvalidParametersAndUnknownOperations() async {
    let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine())

    let failingCases: [(String, [String: String], String)] = [
        ("midi.send_note", [:], "requires 'note'"),
        ("midi.send_note", ["note": "60", "channel": "16"], "wire byte in 0-15"),
        ("midi.send_note", ["note": "60", "duration_ms": "30001"], "duration_ms"),
        ("midi.note_on", [:], "requires 'note'"),
        ("midi.note_off", [:], "requires 'note'"),
        ("midi.send_cc", ["controller": "74"], "requires 'controller' and 'value'"),
        ("midi.program_change", [:], "requires 'program'"),
        ("midi.aftertouch", [:], "requires 'pressure'"),
        ("midi.aftertouch", ["value": "128"], "requires 'pressure'"),
        ("midi.send_pitch_bend", ["value": "8192", "channel": "16"], "wire byte in 0-15"),
        ("midi.send_sysex", ["bytes": "7F 7F"], "must start with F0 and end with F7"),
        ("midi.send_sysex", ["bytes": "F0 7F nope F7"], "invalid hex token"),
        ("midi.send_sysex", ["bytes": "F0 80 F7"], "body bytes"),
        ("midi.send_sysex", ["bytes": "F0 " + Array(repeating: "7D", count: 1023).joined(separator: " ") + " F7"], "1024-byte limit"),
        ("midi.send_chord", ["notes": "60, nope,64"], "must contain 1..128"),
        ("midi.send_chord", ["notes": "60,64", "duration_ms": "30001"], "duration_ms"),
        ("midi.step_input", [:], "step_input requires explicit 'note'"),
        ("unknown.operation", [:], "Unknown CoreMIDI operation"),
    ]

    for (operation, params, expectedFragment) in failingCases {
        let result = await channel.execute(operation: operation, params: params)
        #expect(!result.isSuccess)
        #expect(result.message.contains(expectedFragment))
    }
}

@Test func testCoreMIDIChannelCoversRawPitchBendAndAdditionalErrorBranches() async {
    let engine = MockCoreMIDIEngine()
    let channel = CoreMIDIChannel(engine: engine)

    let rawPitchBend = await channel.execute(
        operation: "midi.pitch_bend",
        params: ["value": "12345", "channel": "2"]
    )
    #expect(rawPitchBend.isSuccess)

    let invalidPitchBend = await channel.execute(
        operation: "midi.pitch_bend",
        params: ["value": "not-a-number"]
    )
    #expect(!invalidPitchBend.isSuccess)
    #expect(invalidPitchBend.message.contains("pitch_bend requires 'value'"))

    let missingSysex = await channel.execute(
        operation: "midi.send_sysex",
        params: [:]
    )
    #expect(!missingSysex.isSuccess)
    #expect(missingSysex.message.contains("send_sysex requires 'bytes'"))

    let invalidMMCTime = await channel.execute(
        operation: "mmc.locate",
        params: ["time": "AA:BB:CC:DD"]
    )
    #expect(!invalidMMCTime.isSuccess)
    #expect(invalidMMCTime.message.contains("HH:MM:SS:FF"))

    #expect(await engine.shortMessages == [
        .pitchBend(channel: 2, value: 12_345),
    ])
}

@Test func testCoreMIDIChannelVirtualPortDefaultNameAndFailurePaths() async {
    let defaultManager = MockVirtualPortManager()
    let defaultChannel = CoreMIDIChannel(engine: MockCoreMIDIEngine(), portManager: defaultManager)
    let defaultResult = await defaultChannel.execute(operation: "midi.create_virtual_port", params: [:])
    #expect(defaultResult.isSuccess)
    #expect(await defaultManager.createdNames == ["LogicProMCP-Virtual"])

    let failingManager = MockVirtualPortManager(failure: .createPortFailed)
    let failingChannel = CoreMIDIChannel(engine: MockCoreMIDIEngine(), portManager: failingManager)
    let failingResult = await failingChannel.execute(
        operation: "midi.create_virtual_port",
        params: ["name": "Broken-Port"]
    )
    #expect(!failingResult.isSuccess)
    #expect(failingResult.message.contains("Failed to create virtual port"))
}

@Test func testCoreMIDIChannelStartStopAndHealthLifecycle() async {
    let engine = MockCoreMIDIEngine(active: false)
    let channel = CoreMIDIChannel(engine: engine)

    let unavailable = await channel.healthCheck()
    #expect(!unavailable.available)

    try? await channel.start()
    #expect(await engine.startCount == 1)

    let healthy = await channel.healthCheck()
    #expect(healthy.available)
    #expect(healthy.detail.contains("virtual ports created"))

    await channel.stop()
    #expect(await engine.stopCount == 1)
    let afterStop = await channel.healthCheck()
    #expect(!afterStop.available)
}

@Test func testCoreMIDIChannelStartPropagatesEngineFailure() async {
    let channel = CoreMIDIChannel(
        engine: MockCoreMIDIEngine(active: false, startFailure: .startFailed)
    )

    do {
        try await channel.start()
        Issue.record("Expected CoreMIDIChannel.start() to propagate engine failure")
    } catch MockCoreMIDIHarnessError.startFailed {
        // Expected.
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}
