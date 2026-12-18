import Testing
@testable import LogicProMCP

@Test func testChannelIDEnumContainsNewCases() {
    // Verify new channel IDs exist and have rawValues
    #expect(ChannelID.mcu.rawValue == "MCU")
    #expect(ChannelID.midiKeyCommands.rawValue == "MIDIKeyCommands")
    #expect(ChannelID.scripter.rawValue == "Scripter")
}

@Test func testChannelIDHasOSCSurface() {
    // #1906 Phase 2 brings OSC back as Logic's TouchOSC control surface.
    #expect(ChannelID.osc.rawValue == "OSC")
    #expect(ChannelID.allCases.map(\.rawValue).contains("OSC"))
}
