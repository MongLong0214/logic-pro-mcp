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

@Test func doctorPrincipalDrivesGuidance() {
    var snapshot = DoctorSnapshot(client: .init(name: "Codex"), principal: "Terminal", os: "27.3.1",
                                  permissions: ["Accessibility": "not_granted", "PostEvent": "not_granted"])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.contains("Check Terminal"))
    #expect(snapshot.screen.contains("Protection Override"))
    #expect(!snapshot.screen.contains("typing"))
}

@Test func doctorReportRejectsRawClientFields() {
    var snapshot = DoctorSnapshot(client: .init(name: "/secret", version: "3.19.secret"))
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.markdown.removingPercentEncoding?.contains("secret") == false)
}
