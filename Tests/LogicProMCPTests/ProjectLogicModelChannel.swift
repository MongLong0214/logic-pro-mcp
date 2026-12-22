import Foundation
@testable import LogicProMCP

/// The product's route for each operation, run on `ProjectLogicModel`.
actor ProjectLogicModelChannel: Channel {
    nonisolated let id: ChannelID
    let logic: ProjectLogicModel

    init(id: ChannelID, logic: ProjectLogicModel) { self.id = id; self.logic = logic }
    func start() async throws {}
    func stop() async {}
    func healthCheck() async -> ChannelHealth { .healthy(detail: "model") }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        let saving = params["saving"].map { $0 == "yes" }
        switch (id, operation) {
        case (.accessibility, "project.save"):
            return await AccessibilityChannel.saveProject(path: params["path"], runtime: logic.runtime, environment: logic.environment)
        case (.accessibility, "project.close"):
            return await AccessibilityChannel.closeProject(
                path: params["path"], saving: saving, runtime: logic.runtime, environment: logic.environment)
        case (.accessibility, "project.quit"):
            return await AccessibilityChannel.quitLogic(saving: saving, runtime: logic.runtime, environment: logic.environment)
        default:
            return .error("no route \(id) for \(operation)")
        }
    }
}

extension ProjectLogicModel {
    var environment: AccessibilityChannel.ProjectCommandEnvironment {
        .init(
            modificationDate: { [self] in modificationDate($0) },
            isProvisional: { [self] path, _ in isProvisional(path) },
            terminate: { [self] _ in requestQuit(); return true },
            pause: {}, resultReads: 40
        )
    }
}
