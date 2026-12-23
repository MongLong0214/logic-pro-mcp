import Foundation
import Testing
@testable import LogicProMCP

@Suite("native event backend regression", .serialized)
struct NativeEventBackendRegressionTests {
    @Test("removed external click binary name stays out of critical source surfaces")
    func removedExternalClickBinaryNameStaysOutOfCriticalSources() throws {
        let forbidden = "cli" + "click"
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let paths = [
            "Sources/LogicProMCP/Projects/ExportPanel.swift",
            "Sources/LogicProMCP/Utilities/SetupDoctor.swift",
            "Sources/LogicProMCP/Dispatchers/SystemDispatcher.swift",
        ]

        for path in paths {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            #expect(!text.localizedCaseInsensitiveContains(forbidden), "\(path) reintroduced removed tool name")
        }
    }
}
