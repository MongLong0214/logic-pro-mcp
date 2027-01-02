import Testing
@testable import LogicProMCP

@Suite("OperationRegistry coverage")
struct OperationRegistryCoverageTests {
    private static func operationKey(tool: String, command: String) -> String {
        "\(tool).\(command)"
    }

    private static var publicOperations: Set<String> {
        Set(WorkflowSkillCatalog.publicCommands.flatMap { tool, commands in
            commands.map { operationKey(tool: tool, command: $0) }
        })
    }

    private static var registeredOperations: Set<String> {
        Set(OperationRegistry.specs.map {
            operationKey(tool: $0.tool.rawValue, command: $0.command)
        })
    }

    @Test("registry exactly covers every public command")
    func registryExactlyCoversEveryPublicCommand() {
        let missing = Self.publicOperations.subtracting(Self.registeredOperations).sorted()
        let orphans = Self.registeredOperations.subtracting(Self.publicOperations).sorted()

        #expect(Set(OperationRegistry.specs.map(\.id)) == Set(OperationID.allCases))
        #expect(OperationRegistry.registeredToolRawValues == Set(WorkflowSkillCatalog.publicCommands.keys))
        #expect(Self.registeredOperations.count == OperationRegistry.specs.count)
        #expect(missing.isEmpty, "missing specs: \(missing)")
        #expect(orphans.isEmpty, "orphan specs: \(orphans)")
        #expect(OperationRegistry.validationErrors().isEmpty)
    }

    @Test("registry drives server mutability and deadlines for every public command")
    func registryDrivesServerDecisionsForEveryPublicCommand() throws {
        for tool in WorkflowSkillCatalog.publicCommands.keys.sorted() {
            for command in WorkflowSkillCatalog.publicCommands[tool, default: []].sorted() {
                let spec = try #require(OperationRegistry.spec(tool: tool, command: command))
                let registryDeadline = try #require(
                    OperationRegistry.deadlineSeconds(tool: tool, command: command)
                )

                let isMutating = LogicProServer.isMutatingCommand(tool: tool, command: command)
                #expect(spec.mutability == Mutability.`mutating` ? isMutating : !isMutating)
                #expect(registryDeadline == LogicProServer.commandDeadlineSeconds(
                    tool: tool,
                    command: command
                ))
            }
        }
    }

    @Test("unregistered commands use the safe deadline and mutation fallthrough")
    func unregisteredCommandsUseSafeFallthrough() {
        #expect(OperationRegistry.spec(tool: "logic_audio", command: "import_file") == nil)
        #expect(LogicProServer.commandDeadlineSeconds(tool: "logic_audio", command: "import_file") == 25)
        #expect(!LogicProServer.isMutatingCommand(tool: "logic_audio", command: "import_file"))
        #expect(LogicProServer.commandDeadlineSeconds(tool: "logic_unknown", command: "bounce") == 25)
        #expect(!LogicProServer.isMutatingCommand(tool: "logic_unknown", command: "play"))
    }

    @Test("unclassified mutation targets = 0")
    func everyMutationHasAnExplicitTargetPolicy() {
        let mutating = OperationRegistry.specs.filter { $0.mutability == Mutability.`mutating` }
        let readOnly = OperationRegistry.specs.filter { $0.mutability == .readOnly }
        let targetBearingIDs = Set(mutating
            .filter { $0.target == .acceptsStableTarget }
            .map(\.id))
        let targetless = mutating.filter { $0.target == .none }
        let expectedTargetBearingIDs: Set<OperationID> = [
            .mixerSetVolume,
            .mixerSetPan,
            .mixerSetOutputVerified,
            .mixerInsertPlugin,
            .mixerRemovePlugin,
            .mixerSetInputBusVerified,
            .mixerSetSendOutputVerified,
            .mixerSetSendBypassVerified,
            .mixerSetSendLevelVerified,
            .mixerSetSendModeVerified,
            .mixerEnsureAuxBusVerified,
            .mixerGetSideChainVerified,
            .mixerSetSideChainVerified,
            .pluginsSetParamVerified,
            .pluginsSetEQBandVerified,
            .pluginsInsertVerified,
            .pluginsSetBypassVerified,
            .pluginsApplyParametersVerified,
            .pluginsUndoParametersVerified,
            .tracksSelect,
            .tracksDelete,
            .tracksDuplicate,
            .tracksRename,
            .tracksMute,
            .tracksSolo,
            .tracksArm,
            .tracksArmOnly,
            .tracksSetAutomation,
            .tracksSetInstrument,
            .tracksSetColorVerified,
            .tracksSetInputMonitoring,
            .midiExportTrackMIDI,
            .midiReadTrackNotes,
        ]

        // Exact target membership below covers additions without a redundant global count.
        #expect(targetBearingIDs == expectedTargetBearingIDs)
        #expect(targetless.contains { $0.id == .projectTempoMode })
        #expect(targetless.contains { $0.id == .editRegionTempo })
        #expect(targetless.count == 92)   // #304 binds an observed Tempo List and project path; #971 internally binds a retained project approval; #1692 adds the two continuous winds; #1687 adds one; #1618 remove_plugin; #1588 create_region; #967 remove_aux_bus_verified, which takes a receipt
        #expect(targetBearingIDs.count + targetless.count == mutating.count)
        #expect(readOnly.count + mutating.count == OperationRegistry.specs.count)
        #expect(readOnly.contains { $0.id == .pluginsGetParamVerified })
        #expect(readOnly.allSatisfy {
            [.pluginsGetInventory, .pluginsGetHostParameterManifest, .pluginsGetParamVerified,
             .pluginsGetChannelEQStateVerified, .pluginsPlanParameterChanges, .pluginsGetParametersVerified,
             .mixerGetOutputVerified, .mixerGetInputBusVerified,
             .mixerGetSendDestinationVerified, .mixerGetSendBypassVerified].contains($0.id)
                ? $0.target == .acceptsStableTarget : $0.target == .none
        })
    }
}
