import Foundation

extension DoctorSnapshot {
    struct Condition: Sendable {
        let applies: @Sendable (DoctorSnapshot) -> Bool
        let effect: String
        let source: String
        init(_ applies: @escaping @Sendable (DoctorSnapshot) -> Bool, _ effect: String, _ source: String) {
            self.applies = applies
            self.effect = effect
            self.source = source
        }
    }

    static let conditions: [Condition] = [
        .init({ $0.variant == "creator_studio" }, "Creator Studio is supported with limited testing. Use the reads shown here.", "#1546"),
        .init({ $0.logic.hasPrefix("12.") }, "Logic 12 support is best effort. Check each readable control.", "docs/SETUP.md"),
        .init({ $0.logic != "unknown" && SetupDoctor.compareVersions($0.logic, LogicProSupport.latestValidatedLogicVersion) > 0 }, "This Logic version is newer than the last tested version. Measured reads still count.", "#1585"),
        .init({ $0.os.hasPrefix("27.3.") }, "Users report that control permissions moved to System & App Protection Override. Key commands have a separate check. Unconfirmed here.", "#1967"),
        .init({ $0.client?.name == "Codex" && $0.principal == "Codex" }, "Check Codex (ChatGPT.app) for control access. Codex Computer Use has separate permissions.", "#2051"),
        .init({ $0.observations["Library or Browser"]?.hasPrefix("readable") == true }, "An open browser can change which tracks are visible. Playback is checked separately.", "#2000")
    ]

    var applicable: [Condition] { Self.conditions.filter { $0.applies(self) } }
}
