import Testing
@testable import LogicProMCP

/// #1417 — measured on Logic 13.0 (ko-KR, mono strip): `insert_plugin` "Sample Delay" mounted the
/// plug-in and the slot read back `SmpleDly`, so the readback was called a mismatch and the insert
/// was rolled back (bugs/1417/probe-before-ko.json, setup["Sample Delay"]).
@Test func slotShownAsSmpleDlyMatchesSampleDelay() throws {
    let spec = try #require(AccessibilityChannel.pluginInsertSpec(named: "Sample Delay"))
    #expect(spec.matches("SmpleDly"))
    #expect(spec.matches("Sample Delay"))
    let gain = try #require(AccessibilityChannel.pluginInsertSpec(named: "Gain"))
    #expect(!gain.matches("SmpleDly"))
}
