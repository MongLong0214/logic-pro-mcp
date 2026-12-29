import Testing
@testable import LogicProMCP

@Test func doctorClientIdentity() {
    let session = DoctorClient.Session()
    session.record(.init(name: "codex-mcp-client", version: "1.2.3"))
    session.record(.init(name: "Cursor", version: "4.5"))
    #expect(session.value.name == "Codex")
    #expect(session.value.version == "1.2.3")
    #expect(DoctorClient(name: "/secret").name == "unknown")
    #expect(DoctorClient.number("1.2\nsecret") == "unknown")
}

@Test func doctorRunningVersionNeedsEvidence() {
    func copy(_ version: String) -> DoctorSnapshot.Copy {
        .init(current: false, version: version, installed: "3.19.0", missing: false,
              starter: "unknown", principal: "unknown", midiOwner: false)
    }
    #expect(copy("3.18.0").older)
    #expect(!copy("unknown").older)
    #expect(!copy("3.20.0").older)
}
