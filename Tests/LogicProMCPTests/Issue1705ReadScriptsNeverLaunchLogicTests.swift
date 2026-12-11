import Testing
@testable import LogicProMCP

/// #1705: live, a document-path read 2 s after Logic quit relaunched Logic (`tell application id`
/// launches a quit app), and the poller then kept asking the relaunched, windowless Logic.
@Suite("Issue1705 read scripts never launch Logic")
struct Issue1705ReadScriptsNeverLaunchLogicTests {
    @Test("document reads return before the tell when Logic is not running",
          arguments: [AppleScriptChannel.currentDocumentPathScript(),
                      AppleScriptChannel.currentDocumentIdentityScript()])
    func guardPrecedesTell(script: String) throws {
        let lines = script.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let tell = LogicProTarget.appleScriptTarget().tellApplicationByBundleID
        let tellIndex = try #require(lines.firstIndex(of: tell))
        let app = tell.replacingOccurrences(of: "tell application id", with: "application id")
        let guardLine = "if not (\(app) is running) then return \"\""
        #expect(lines.prefix(tellIndex).contains(guardLine), "\(lines)")
    }
}
