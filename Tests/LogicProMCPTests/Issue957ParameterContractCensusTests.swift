import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #957: every claim in `OperationRegistry.parameterContracts` is driven against the dispatcher it
/// describes. Every channel is a `MockChannel`. "Refused" means the reply is an error and no channel
/// ran. "Accepted" means validation progressed; it does not claim a successful Logic write.
///
/// The claims:
/// - every command with parameters has a contract, and it names exactly the command's allowed
///   parameters;
/// - an enforced parameter given a value outside its kind is refused, alone with the required groups
///   and again beside every other enforced parameter's sample;
/// - a request missing one required group is refused;
/// - a request with every required group filled from samples is accepted.
// Dispatching the samples also records traces. Serialize with tests that
// temporarily clear or count the process-wide trace store.
extension OperationTraceTests {
@Suite("#957 parameter contracts against the dispatchers")
struct Issue957ParameterContractCensusTests {
    /// A temporary Logic project package, as `isValidExistingProjectPackage` reads one.
    private static func temporaryProject(owned: inout [TestScratch]) -> String {
        let item = TestScratch("lpm-957-", suffix: ".logicx")
        owned.append(item)
        let project = item.url
        let resources = project.appendingPathComponent("Resources", isDirectory: true)
        let alternative = project.appendingPathComponent("Alternatives/000", isDirectory: true)
        try? FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: alternative, withIntermediateDirectories: true)
        try? Data("plist".utf8).write(to: resources.appendingPathComponent("ProjectInformation.plist"))
        try? Data("project".utf8).write(to: alternative.appendingPathComponent("ProjectData"))
        return project.path
    }

    /// Samples that must exist on disk, made when a request carries the contract's placeholder:
    /// open and the export commands take an existing project, import_file a MIDI file.
    private static func materialize(_ spec: OperationSpec, _ params: [String: Value],
                                    owned: inout [TestScratch], midi: inout SMFWriter.TemporaryMIDIFile?) -> [String: Value] {
        var params = params
        let placeholder = OperationRegistry.parameterContracts[spec.id]?.params["path"]?.sample
        switch spec.id.rawValue {
        case "project.open":
            if params["path"] == placeholder { params["path"] = .string(temporaryProject(owned: &owned)) }
        case "project.export_plan", "project.export_run", "project.export_resume":
            // Only a placeholder the request carries is replaced; an omitted key stays omitted, so an
            // empty request reaches the planner empty (#1104 review R3, R3-01: this used to add
            // `path` and `output_root` to every request, which hid the planner's refusal).
            let samples = OperationRegistry.parameterContracts[spec.id]?.params
            for key in ["path", "project"] where params[key] != nil && params[key] == samples?[key]?.sample {
                params[key] = .string(temporaryProject(owned: &owned))
            }
            if params["projects"] != nil, params["projects"] == samples?["projects"]?.sample {
                params["projects"] = .array([.string(temporaryProject(owned: &owned))])
            }
            for key in ["output_root", "outputRoot"] where params[key] != nil && params[key] == samples?[key]?.sample {
                let output = TestScratch("lpm-957-out-")
                owned.append(output)
                params[key] = .string(output.url.path)
            }
        case "midi.import_file":
            if params["path"] == placeholder, let file = try? SMFWriter.temporaryMIDIFile() {
                midi = file
                try? twoTrackMIDIFile.write(to: file.fileURL)
                params["path"] = .string(file.fileURL.path)
            }
        default:
            break
        }
        return params
    }

    private static func dispatch(_ spec: OperationSpec, _ given: [String: Value],
                                 targetRegistry: TargetRegistry? = nil) async -> (result: CallTool.Result, channelRan: Bool) {
        var owned: [TestScratch] = []
        var midi: SMFWriter.TemporaryMIDIFile?
        defer {
            for item in owned { item.remove() }
            if let midi { SMFWriter.cleanupTemporaryMIDIFile(midi) }
        }
        let params = materialize(spec, given, owned: &owned, midi: &midi)
        let router = ChannelRouter()
        var channels: [MockChannel] = []
        for id in ChannelID.allCases {
            let channel = MockChannel(id: id)
            await router.register(channel)
            channels.append(channel)
        }
        // Two tracks, so an index-bound write can be corroborated by the name expected there.
        let cache = StateCache()
        await cache.updateTracks([TrackState(id: 0, name: "Track 1", type: .audio),
                                  TrackState(id: 1, name: "Track 2", type: .audio)])
        let names: @Sendable () -> [Int: String]? = { [0: "Track 1", 1: "Track 2"] }
        let command = spec.command
        let result: CallTool.Result
        switch spec.tool {
        case .logicTransport:
            result = await TransportDispatcher.handle(command: command, params: params, router: router, cache: cache, sleep: { _ in }, windState: TransportWindState())
        case .logicMixer:
            result = await MixerDispatcher.handle(command: command, params: params, router: router, cache: cache,
                                                  sagaJournal: SagaJournal(), verifiedGate: VerifiedOpGate())
        case .logicNavigate:
            result = await NavigateDispatcher.handle(command: command, params: params, router: router, cache: cache)
        case .logicAudio:
            result = await AudioDispatcher.handle(command: command, params: params)
        case .logicSystem:
            result = await FeatureFlags.withAdr004MutationSagaForTests(false) {
                await SystemDispatcher.handle(
                    command: command,
                    params: params,
                    router: router,
                    cache: cache,
                    requestAutomation: { .init(accessibility: true, automationLogicPro: true) },
                    doctor: { SetupDoctor.deadlineReport(DoctorSnapshot(screen: "Fixture doctor response.")) },
                    midiKeyCommandSetup: { _, _ in .checked([.init(operation: "transport.toggle_metronome", inspection: .missing)]) }
                )
            }
        case .logicPlugins:
            result = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: command, params: params, router: router, cache: cache,
                                                    liveTrackNames: names)
        case .logicEdit:
            result = await EditDispatcher.handle(command: command, params: params, router: router, cache: cache)
        case .logicProject:
            result = await ProjectDispatcher.handle(command: command, params: params, router: router, cache: cache)
        case .logicMidi:
            result = await MIDIDispatcher.handle(command: command, params: params, router: router, cache: cache)
        case .logicTracks:
            var request = params
            var registry = targetRegistry
            if spec.id == .tracksSetColorVerified, let batch = params["colors"],
               batch == OperationRegistry.parameterContracts[spec.id]?.params["colors"]?.sample,
               var row = batch.arrayValue?.first?.objectValue {
                // The batch validates every reference before it can report a missing saved binding.
                let issued = TargetRegistry()
                let descriptor = TargetDescriptor(trackIndex: 0, trackName: "Track 1")
                let ref = await issued.bind(kind: .track, descriptor: descriptor, fingerprint: descriptor.fingerprint)
                row["target_ref"] = .string(ref.rawValue)
                request["colors"] = .array([.object(row)])
                registry = issued
            }
            result = await TrackDispatcher.handle(command: command, params: request, router: router, cache: cache,
                targetRegistry: registry, liveTrackNames: names, replaceFolder: { _, _, action, _, router in
                    await router.route(operation: "track.stack", params: ["action": action])
                })
        }
        var ran = false
        for channel in channels where !(await channel.executedOps.isEmpty) {
            ran = true
        }
        // The verified plugin commands check their input in the Accessibility channel, which a
        // MockChannel does not. The channel's own entry point answers what the dispatcher passed, and
        // that answer is the outcome, never the mock's success (#1104 review R3, R3-01; supplementary
        // review SUP-02/06). The replay preserves the channel's refusal or validated progress.
        // #1906: the OSC rung runs before Accessibility on the verified writes and receives the
        // same parameters, so whichever verifying channel the mock router reached is replayed.
        var verifying: MockChannel?
        for channel in channels where [.osc, .accessibility].contains(channel.id) {
            if verifying == nil, !(await channel.executedOps.isEmpty) { verifying = channel }
        }
        if spec.tool == .logicPlugins, let verifying,
           let passed = await verifying.executedOps.last?.1 {
            guard let answer = await channelAnswer(command, passed) else {
                Issue.record("No channel replay for plugins.\(command)")
                return (toolInvalidParamsResult("channel replay unavailable"), false)
            }
            return (toolTextResult(answer.message, isError: !answer.isSuccess), false)
        }
        return (result, ran)
    }

    @Test("a named Channel EQ write without a unit is refused before anything is changed")
    func aNamedEQWriteWithoutAUnitIsRefused() async throws {
        // #1104 supplementary review, SUP-06. The front document reads as the requested project, so the
        // write reaches the unit check, which comes before any AX change; with no unit it stops there.
        let builder = FakeAXRuntimeBuilder()
        let answer = await AccessibilityChannel.defaultSetEQBandVerified(
            params: ["track": "0", "insert": "0", "band": "Low Cut", "parameter": "Frequency", "value": "0",
                     "mode": "duplicate_applyback", "project_expected_path": "/tmp/lpm-957.logicx"],
            runtime: builder.makeLogicRuntime(appElement: builder.element(958)),
            frontDocumentPath: { "/tmp/lpm-957.logicx" })
        #expect(!answer.isSuccess)
        #expect(answer.message.contains("invalid_params"), "\(answer.message.prefix(200))")
        #expect(answer.message.contains("unit"), "\(answer.message.prefix(200))")
        let full = try #require(await Self.channelAnswer("set_eq_band_verified", [
            "track": "0", "insert": "0", "band": "Low Cut", "parameter": "Frequency", "value": "20",
            "unit": "Hz", "mode": "duplicate_applyback", "project_expected_path": "/tmp/lpm-957.logicx",
        ]))
        // With a unit validation progresses to target acquisition. This empty AX tree has no
        // Mixer to bind, so it refuses before selection rather than authorizing a later target.
        let object = try #require(sharedJSONObject(full.message))
        #expect(object["state"] as? String == "C")
        #expect(object["error"] as? String == "incomplete_inventory")
        #expect(!(try #require(object["write_attempted"] as? Bool)))
        let entry = try #require(OperationCatalog.snapshot().operations.first { $0.id == "plugins.set_eq_band_verified" })
        let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
        var request: [String: Value] = [
            "track": .int(0), "insert": .int(0), "band": .string("Low Cut"), "parameter": .string("Frequency"),
            "value": .int(20), "unit": .string("Hz"), "mode": .string("duplicate_applyback"),
            "project_expected_path": .string("/tmp/lpm-957.logicx"),
        ]
        #expect(Self.schemaAdmits(branch, request))
        request["unit"] = nil
        #expect(!Self.schemaAdmits(branch, request))
    }

    /// The channel's refusals of a request's own input, before it reads Logic (#1104 supplementary
    /// review, SUP-02: unsupported_mode and project_path_required were credited as acceptance).
    private static let channelInputRefusals = [
        "invalid_params", "unsupported_mode", "project_path_required", "index_binding_corroboration_required",
    ]

    /// The Accessibility channel's answer to the parameters the dispatcher passed, through its entry
    /// points with a fake AX tree. Named EQ gets a matching injected document path so its unit check
    /// runs; the empty tree then refuses selection. Other writes stop at the document comparison.
    private static func channelAnswer(_ command: String, _ params: [String: String]) async -> ChannelResult? {
        let builder = FakeAXRuntimeBuilder()
        let runtime = builder.makeLogicRuntime(appElement: builder.element(957))
        let noDocument: AccessibilityChannel.FrontDocumentPathProvider = { nil }
        switch command {
        case "get_inventory":
            return await AccessibilityChannel.defaultGetPluginInventory(
                params: params, runtime: runtime, revealMixer: { _ in (nil, .childrenUnreadBeforeReveal) })
        case "set_param_verified":
            return await AccessibilityChannel.defaultSetParamVerified(params: params, runtime: runtime, frontDocumentPath: noDocument)
        case "set_eq_band_verified":
            return await AccessibilityChannel.defaultSetEQBandVerified(
                params: params, runtime: runtime,
                frontDocumentPath: { params["project_expected_path"] },
                pluginWindowOpener: { _, _, _, _, _ in nil })
        case "insert_verified":
            return await AccessibilityChannel.defaultInsertVerified(params: params, runtime: runtime, frontDocumentPath: noDocument)
        default:
            return nil
        }
    }

    private static func refused(_ outcome: (result: CallTool.Result, channelRan: Bool)) -> Bool {
        (outcome.result.isError ?? false) && !outcome.channelRan
    }

    /// Whether `outside` was refused because of what differs from `control`: the control reached a
    /// channel and the request did not, or the control answered without an error and the request
    /// with one, or only the request's error is invalid_params. A request refused for a reason the
    /// control shares (a marker that is not there) is not attributed to the parameter.
    private static func attributable(control: (result: CallTool.Result, channelRan: Bool),
                                     outside: (result: CallTool.Result, channelRan: Bool)) -> Bool {
        guard refused(outside) else { return false }
        if control.channelRan { return true }
        if !(control.result.isError ?? false) { return true }
        return !inputRefusal(control.result) && inputRefusal(outside.result)
    }

    /// A refusal of the request's own input, before Logic is read.
    private static func inputRefusal(_ result: CallTool.Result) -> Bool {
        let text = sharedToolText(result)
        return channelInputRefusals.contains(where: { text.contains($0) })
    }

    /// Past parameter validation: a channel ran, or the reply is not an invalid_params refusal. A
    /// command that answers in the server (a trace that is not there, an audio path that does not
    /// open) is past validation when it says so.
    private static func accepted(_ outcome: (result: CallTool.Result, channelRan: Bool)) -> Bool {
        outcome.channelRan || !inputRefusal(outcome.result)
    }

    private static func describe(_ outcome: (result: CallTool.Result, channelRan: Bool)) -> String {
        "isError=\(outcome.result.isError ?? false) channelRan=\(outcome.channelRan) "
            + String(sharedToolText(outcome.result).prefix(160))
    }

    /// The samples for one alternative of a group (`category+preset` is two keys), or nil when a key
    /// has none.
    private static func samples(_ contract: OperationParameterContract, _ alternative: String) -> [String: Value]? {
        var params: [String: Value] = [:]
        for key in OperationParameterContract.keys(of: alternative) {
            guard let sample = contract.params[key]?.sample else { return nil }
            params[key] = sample
        }
        return params
    }

    /// An alternative with samples from each required group, preferring a group's alternative that
    /// holds `prefer` (left for the caller to fill), and `choosing` a given alternative for a group.
    private static func filling(_ contract: OperationParameterContract, prefer: String? = nil,
                                skipping skipped: Int? = nil,
                                choosing chosen: (group: Int, alternative: String)? = nil) -> [String: Value]? {
        var params: [String: Value] = [:]
        for (offset, group) in contract.required.enumerated() where offset != skipped {
            if let prefer, group.contains(where: { OperationParameterContract.keys(of: $0).contains(prefer) }) { continue }
            let alternatives = chosen?.group == offset ? [chosen!.alternative] : group
            guard let filled = alternatives.lazy.compactMap({ Self.samples(contract, $0) }).first else { return nil }
            params.merge(filled) { _, new in new }
        }
        return params
    }

    /// Add samples for every dependency triggered by `params`, including transitive ones. This
    /// keeps a kind test's control request valid while changing only the value under test.
    private static func satisfyingDependencies(
        _ contract: OperationParameterContract,
        _ params: [String: Value]
    ) -> [String: Value]? {
        var result = params
        var changed = true
        while changed {
            changed = false
            for (key, companions) in contract.dependentRequired where result[key] != nil {
                for companion in companions where result[companion] == nil {
                    guard let sample = contract.params[companion]?.sample else { return nil }
                    result[companion] = sample
                    changed = true
                }
            }
        }
        return result
    }

    /// Whether `params` satisfies the branch schema's `params` object as projected: each property's
    /// schema, `additionalProperties`, and the `allOf` of `required` / `anyOf` groups.
    private static func schemaAdmits(_ branch: Value, _ params: [String: Value]) -> Bool {
        guard let object = branch.objectValue?["properties"]?.objectValue?["params"]?.objectValue else { return false }
        let properties = object["properties"]?.objectValue ?? [:]
        for (key, value) in params {
            guard let schema = properties[key] else {
                if object["additionalProperties"] == .bool(false) { return false }
                continue
            }
            if !admits(schema, value) { return false }
            if let allowed = schema.objectValue?["enum"]?.arrayValue, !allowed.contains(value) { return false }
        }
        for (key, required) in object["dependentRequired"]?.objectValue ?? [:]
        where params[key] != nil {
            let companions = required.arrayValue?.compactMap(\.stringValue) ?? []
            if !companions.allSatisfy({ params[$0] != nil }) { return false }
        }
        func satisfies(_ rule: Value) -> Bool {
            let rule = rule.objectValue ?? [:]
            if let anyOf = rule["anyOf"]?.arrayValue { return anyOf.contains(where: satisfies) }
            let keys = rule["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return keys.allSatisfy { params[$0] != nil }
        }
        return (object["allOf"]?.arrayValue ?? []).allSatisfy(satisfies)
    }

    @Test("the parameter reader's rich schema matches its required reference and input refusals")
    func parameterReadContractMatchesDispatcher() async throws {
        let spec = try #require(OperationRegistry.spec(tool: "logic_plugins", command: "get_param_verified"))
        let contract = try #require(OperationRegistry.parameterContracts[spec.id])
        let entry = try #require(OperationCatalog.snapshot().operations.first { $0.id == spec.id.rawValue })
        let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
        let control = try #require(Self.filling(contract))
        #expect(Self.schemaAdmits(branch, control))
        #expect(Self.accepted(await Self.dispatch(spec, control)))
        for key in ["target_ref", "param"] {
            var missing = control
            missing.removeValue(forKey: key)
            #expect(!Self.schemaAdmits(branch, missing))
            #expect(Self.refused(await Self.dispatch(spec, missing)))
            var malformed = control
            malformed[key] = .object(["not": .string("a reference or parameter")])
            #expect(!Self.schemaAdmits(branch, malformed))
            #expect(Self.refused(await Self.dispatch(spec, malformed)))
        }
    }

    @Test("every command with parameters has a contract naming exactly its parameters")
    func contractsCoverTheRegistry() {
        var problems: [String] = []
        for spec in OperationRegistry.specs where !spec.allowedParams.isEmpty {
            guard let contract = OperationRegistry.parameterContracts[spec.id] else {
                problems.append("\(spec.id.rawValue): no contract")
                continue
            }
            let named = Set(contract.params.keys)
            if named != spec.allowedParams {
                problems.append("\(spec.id.rawValue): contract \(named.sorted()) vs allowed \(spec.allowedParams.sorted())")
            }
            for group in contract.required
            where group.isEmpty || !Set(group.flatMap(OperationParameterContract.keys(of:))).isSubset(of: spec.allowedParams) {
                problems.append("\(spec.id.rawValue): required group \(group) names an unknown key")
            }
            for (key, companions) in contract.dependentRequired {
                let named = Set([key] + companions)
                if companions.isEmpty || companions.contains(key) || !named.isSubset(of: spec.allowedParams) {
                    problems.append("\(spec.id.rawValue): dependent requirement \(key) -> \(companions) is invalid")
                }
            }
            for (key, rule) in contract.params where (rule.kind == nil) == (rule.reason == nil) {
                problems.append("\(spec.id.rawValue).\(key): a rule is enforced with a kind or unconstrained with a reason")
            }
        }
        for id in OperationRegistry.parameterContracts.keys where OperationRegistry.specs.first(where: { $0.id == id })?.allowedParams.isEmpty ?? true {
            problems.append("\(id.rawValue): a contract for a command with no parameters")
        }
        let complete = problems.isEmpty
        #expect(complete, "\(problems.joined(separator: "\n"))")
    }

    /// Confirmation has a cross-field contract: a string is only a valid control for
    /// the exact selected two-step plan. Use an unregistered insert so validation
    /// can progress without granting any target or invoking a real channel.
    private static func confirmedSagaKindControl(_ params: [String: Value]) throws -> [String: Value] {
        var control = params
        let values: [(String, String, Value, Value)] = [
            ("threshold", "normalized", .double(38), .double(60)),
            ("limiter_on", "boolean", .bool(true), .bool(false)),
        ]
        control["steps"] = .array(values.map { param, unit, value, before in .object([
            "operation_id": .string("plugins.set_param_verified"),
            "target_ref": .string("ins_00000000-0000-0000-0000-000000000957"),
            "params": .object(["param": .string(param), "unit": .string(unit),
                "value": value, "expected_before": before]),
            "expected_inverse": .object(["operation_id": .string("plugins.set_param_verified"),
                "value_parameter": .string("value")]),
        ]) })
        control.removeValue(forKey: "confirmed_plan_hash")
        control["confirmed_plan_hash"] = .string(SagaJournal.planHash(try SagaWire.plan(from: control)))
        return control
    }

    /// The ratio sample is Compressor advice. Bind it to the sample insert before
    /// changing one field. Reset cannot be combined with an issued recommendation.
    private static func recommendationKindControl(_ params: [String: Value]) throws -> [String: Value] {
        var control = params
        let target = try #require(params["target_ref"]?.stringValue)
        let changes = try #require(params["changes"])
        let fingerprint = try #require(params["recommendation"]?.objectValue?["artifact_fingerprint"]?.stringValue)
        let receipt = try #require(PluginsDispatcher.issueAdvice(
            plugin: OSCParameterTable.compressor, fingerprint: fingerprint,
            changes: ResourceHandlers.jsonObject(changes), target: target))
        control["recommendation"] = .object(receipt.mapValues { .string($0) })
        control["confirmed"] = .bool(true)
        if control["reset"] != nil { control["reset"] = .bool(false) }
        return control
    }

    @Test func tempoRefusalsNameTheInvalidField() async throws {
        let cases: [(OperationID, String, [String: Value])] = [
            (.projectTempoMode, "mode", ["mode": .string("other"), "confirmed": .bool(true)]),
            (.projectTempoMode, "confirmed", ["mode": .string("keep"), "confirmed": .int(1)]),
            (.editRegionTempo, "flex", ["flex": .int(1), "confirmed": .bool(true)]),
            (.editRegionTempo, "smart_tempo", ["smart_tempo": .int(1), "confirmed": .bool(true)]),
            (.editRegionTempo, "confirmed", ["flex": .bool(false), "confirmed": .string("true")])
        ]
        for (id, key, params) in cases {
            let spec = try #require(OperationRegistry.specs.first { $0.id == id })
            let outcome = await Self.dispatch(spec, params)
            #expect(Self.refused(outcome))
            let hint = try #require(outcome.result.structuredContent?.objectValue?["hint"]?.stringValue)
            #expect(hint.contains(key))
        }
    }

    @Test func malformedAuxFieldsAreDiagnosedBeforeMissingApproval() async throws {
        let spec = try #require(OperationRegistry.spec(tool: "logic_mixer", command: "ensure_aux_bus_verified"))
        let contract = try #require(OperationRegistry.parameterContracts[spec.id])
        for (key, rule) in contract.params {
            guard let kind = rule.kind else { continue }
            var params: [String: Value] = ["track": .int(0), "idempotency_key": .string("auxbus_preview")]
            params[key] = kind.outsideValue
            let outcome = await Self.dispatch(spec, params)
            #expect(Self.refused(outcome))
            let hint = try #require(sharedJSONObject(sharedToolText(outcome.result))?["hint"] as? String)
            #expect(hint.contains(key))
        }
    }

    @Test("an enforced parameter given a value outside its kind is refused before any channel runs")
    func enforcedKindsAreRefused() async throws {
        var problems: [String] = []
        for spec in OperationRegistry.specs {
            guard let contract = OperationRegistry.parameterContracts[spec.id] else { continue }
            for (key, rule) in contract.params.sorted(by: { $0.key < $1.key }) {
                guard let kind = rule.kind else { continue }
                guard let alone = Self.filling(contract, prefer: key) else {
                    problems.append("\(spec.id.rawValue).\(key): a required group has no sample")
                    continue
                }
                var beside = alone
                for (other, otherRule) in contract.params where other != key && otherRule.kind != nil {
                    beside[other] = otherRule.sample
                }
                for (label, context) in [("alone", alone), ("beside the others", beside)] {
                    var control = context
                    control[key] = rule.sample
                    guard let dependencyComplete = Self.satisfyingDependencies(contract, control) else {
                        problems.append("\(spec.id.rawValue).\(key): a dependency has no sample")
                        continue
                    }
                    control = dependencyComplete
                    // Mutually exclusive alternatives need separate valid controls.
                    switch spec.id {
                    case .editRegionTempo:
                        if ["smart_tempo", "delete_flex_markers"].contains(key) { control.removeValue(forKey: "flex") }
                        else {
                            for other in ["smart_tempo", "delete_flex_markers"] { control.removeValue(forKey: other) }
                            control["flex"] = .bool(true)
                        }
                    case .projectOrganizePlan:
                        control.removeValue(forKey: key == "capture_current" ? "snapshot_id" : "capture_current")
                    case .tracksSetColorVerified:
                        if key == "colors" {
                            for single in ["target_ref", "color", "expected_before"] { control.removeValue(forKey: single) }
                        } else {
                            control.removeValue(forKey: "colors")
                            let single = try #require(Self.samples(contract, "target_ref+color+expected_before"))
                            control.merge(single) { current, _ in current }
                        }
                    case .tracksStack:
                        if key != "action" { control["action"] = .string("create") }
                        else { control.removeValue(forKey: "name") }
                    default: break
                    }
                    if spec.id == .systemSagaExecute, control["confirmed_plan_hash"] != nil {
                        control = try Self.confirmedSagaKindControl(control)
                    }
                    if spec.id == .pluginsApplyParametersVerified, control["recommendation"] != nil {
                        control = try Self.recommendationKindControl(control)
                    }
                    // Change only the parameter being tested, preserving the valid
                    // cross-field control instead of testing two invalid requests.
                    var outside = control
                    outside[key] = kind.outsideValue
                    let controlled = await Self.dispatch(spec, control)
                    let refusedOutside = await Self.dispatch(spec, outside)
                    if !Self.attributable(control: controlled, outside: refusedOutside) {
                        problems.append("\(spec.id.rawValue).\(key)=\(kind.rawValue) \(label): control "
                            + "\(Self.describe(controlled)) / outside \(Self.describe(refusedOutside))")
                    }
                }
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
    }

    @Test("each allowed value is taken, and a value outside the list is refused for that reason")
    func allowedValuesAreTheDispatchers() async {
        var problems: [String] = []
        for spec in OperationRegistry.specs {
            guard let contract = OperationRegistry.parameterContracts[spec.id] else { continue }
            for (key, rule) in contract.params.sorted(by: { $0.key < $1.key }) {
                guard let allowed = rule.allowed, let base = Self.filling(contract, prefer: key) else { continue }
                var control = base
                control[key] = rule.sample
                guard let complete = Self.satisfyingDependencies(contract, control) else {
                    problems.append("\(spec.id.rawValue).\(key): a dependency has no sample")
                    continue
                }
                control = complete
                let controlled = await Self.dispatch(spec, control)
                for value in allowed {
                    var request = control
                    request[key] = .string(value)
                    if spec.id == .tracksStack, key == "action" {
                        switch value {
                        case "move":
                            request["indices"] = .array([.int(1)])
                            request["after_index"] = .int(0)
                            request["confirmed"] = .bool(true)
                        case "add", "remove":
                            request["indices"] = .array([.int(1)])
                            request["stack_index"] = .int(0)
                        default: break
                        }
                    }
                    let outcome = await Self.dispatch(spec, request)
                    if !Self.accepted(outcome) {
                        problems.append("\(spec.id.rawValue).\(key)=\(value) refused: \(Self.describe(outcome))")
                    }
                }
                var outside = control
                outside[key] = .string("lpm-957-not-a-listed-value")
                let refusedOutside = await Self.dispatch(spec, outside)
                if !Self.attributable(control: controlled, outside: refusedOutside) {
                    problems.append("\(spec.id.rawValue).\(key): an unlisted value was not refused for itself: "
                        + Self.describe(refusedOutside))
                }
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
    }

    @Test("a request missing a required group is refused, and one with every group filled is accepted")
    func requiredGroupsAreRequired() async {
        var problems: [String] = []
        let entries = OperationCatalog.snapshot().operations
        for spec in OperationRegistry.specs {
            guard let contract = OperationRegistry.parameterContracts[spec.id],
                  !contract.required.isEmpty || !contract.dependentRequired.isEmpty,
                  let entry = entries.first(where: { $0.id == spec.id.rawValue }) else { continue }
            guard let full = Self.filling(contract) else {
                problems.append("\(spec.id.rawValue): a required group has no sample")
                continue
            }
            let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
            let accepted = await Self.dispatch(spec, full)
            if !Self.accepted(accepted) {
                problems.append("\(spec.id.rawValue) with \(full.keys.sorted()): refused: \(Self.describe(accepted))")
            }
            for (offset, group) in contract.required.enumerated() {
                guard var missing = Self.filling(contract, skipping: offset) else { continue }
                let groupKeys = Set(group.flatMap { OperationParameterContract.keys(of: $0) })
                for (key, value) in full where !groupKeys.contains(key) { missing[key] = value }
                let outcome = await Self.dispatch(spec, missing)
                if !Self.attributable(control: accepted, outside: outcome) {
                    problems.append("\(spec.id.rawValue) without \(group): \(Self.describe(outcome))")
                }
            }
            for (key, companions) in contract.dependentRequired {
                guard var control = Self.filling(contract), let sample = contract.params[key]?.sample else {
                    problems.append("\(spec.id.rawValue).\(key): a dependency control has no sample")
                    continue
                }
                control[key] = sample
                guard let complete = Self.satisfyingDependencies(contract, control) else {
                    problems.append("\(spec.id.rawValue).\(key): a dependency companion has no sample")
                    continue
                }
                let accepted = await Self.dispatch(spec, complete)
                if !Self.accepted(accepted) || !Self.schemaAdmits(branch, complete) {
                    problems.append("\(spec.id.rawValue).\(key): complete dependency was not accepted")
                }
                for companion in companions {
                    var missing = complete
                    missing.removeValue(forKey: companion)
                    let outcome = await Self.dispatch(spec, missing)
                    if !Self.attributable(control: accepted, outside: outcome) {
                        problems.append("\(spec.id.rawValue).\(key) without \(companion): \(Self.describe(outcome))")
                    }
                    if Self.schemaAdmits(branch, missing) {
                        problems.append("\(spec.id.rawValue).\(key) without \(companion): schema admitted it")
                    }
                }
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
    }

    @Test("a request the dispatcher refuses for missing parameters is one the schema refuses, and every alternative is taken and admitted")
    func requirementsAreAllDeclared() async {
        var problems: [String] = []
        let entries = OperationCatalog.snapshot().operations
        for spec in OperationRegistry.specs where !spec.allowedParams.isEmpty {
            guard let contract = OperationRegistry.parameterContracts[spec.id],
                  let entry = entries.first(where: { $0.id == spec.id.rawValue }) else { continue }
            let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
            // An empty request refused as invalid_params names a requirement the contract must hold
            // (#1104 review R1: goto_position, clear_traces and set_instrument's pair were missing).
            let empty = await Self.dispatch(spec, [:])
            let refusedEmpty = Self.refused(empty) && sharedToolText(empty.result).contains("invalid_params")
            if refusedEmpty && Self.schemaAdmits(branch, [:]) {
                problems.append("\(spec.id.rawValue): an empty request is refused, and the schema admits it: \(Self.describe(empty))")
            }
            for (offset, group) in contract.required.enumerated() {
                // A stable target reference must be issued by a target registry first; this census
                // issues nested colors references only. Top-level references have their own test.
                for alternative in group where !OperationParameterContract.keys(of: alternative).contains("target_ref") {
                    guard let request = Self.filling(contract, choosing: (offset, alternative)) else {
                        problems.append("\(spec.id.rawValue): the alternative \(alternative) has no samples")
                        continue
                    }
                    let outcome = await Self.dispatch(spec, request)
                    if !Self.accepted(outcome) {
                        problems.append("\(spec.id.rawValue) with \(alternative): refused: \(Self.describe(outcome))")
                    }
                    if !Self.schemaAdmits(branch, request) {
                        problems.append("\(spec.id.rawValue) with \(alternative): the schema refuses \(request.keys.sorted())")
                    }
                }
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
    }

    @Test("a plugin-insert target_ref stands for the track and the insert in the schema, as it does in the dispatcher")
    func aPluginInsertReferenceStandsForTrackAndInsert() async throws {
        // #1104 supplementary review, SUP-01: insert was required even beside a plugin-insert reference,
        // which the dispatcher resolves to both (ADR002ATargetKindTests drive that runtime path).
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
        let entries = OperationCatalog.snapshot().operations
        var problems: [String] = []
        for id in ["plugins.set_param_verified", "plugins.set_eq_band_verified", "plugins.insert_verified"] {
            guard let contract = OperationRegistry.parameterContracts[OperationID(rawValue: id)!],
                  let entry = entries.first(where: { $0.id == id }) else {
                problems.append("\(id): not registered")
                continue
            }
            let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
            var request: [String: Value] = [:]
            for (key, rule) in contract.params where !["track", "insert", "slot", "expected_name"].contains(key) {
                if let sample = rule.sample { request[key] = sample }
            }
            let cache = StateCache()
            await cache.updateTracks([TrackState(id: 0, name: "Track 1", type: .audio)])
            let registry = TargetRegistry()
            let descriptor = TargetDescriptor(trackIndex: 0, trackName: "Track 1")
            let observedPlugin: String
            switch id {
            case "plugins.insert_verified": observedPlugin = ""
            case "plugins.set_eq_band_verified": observedPlugin = "logic.stock.effect.channel_eq"
            default:
                observedPlugin = VerifiedPluginCatalog.canonicalPluginID(from: request["plugin"]?.stringValue ?? "") ?? ""
            }
            let fingerprint = "\(descriptor.fingerprint)|insert=2|plugin=\(observedPlugin)"
            let reference = await registry.bind(kind: .pluginInsert, descriptor: descriptor, fingerprint: fingerprint)
            request["target_ref"] = .string(reference.rawValue)
            if !Self.schemaAdmits(branch, request) { problems.append("\(id): the schema refuses \(request.keys.sorted())") }
            let router = ChannelRouter()
            let channel = MockChannel(id: .accessibility, successEnvelope: HonestContract.encodeV2StateA())
            await router.register(channel)
            let result = await PluginsDispatcher.handle(
                verifiedGate: VerifiedOpGate(), command: entry.command, params: request, router: router,
                cache: cache, targetRegistry: registry)
            let failed = try #require(result.isError)
            #expect(!failed, "\(sharedToolText(result))")
            let dispatched = try #require(await channel.executedOps.first)
            #expect(dispatched.1["track"] == "0")
            #expect(dispatched.1["insert"] == "2")
            request["target_ref"] = nil
            if Self.schemaAdmits(branch, request) { problems.append("\(id): the schema admits no track, insert or reference") }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
        }
    }

    @Test("the census's schema check implements every keyword the params schemas use")
    func theSchemaCheckCoversTheSchemaVocabulary() {
        // #1104 review R1 asked for actual schema validation. `schemaAdmits` is a subset validator;
        // it is a validator for these schemas only while they use no keyword it skips. A skipped
        // keyword (a `pattern`, a `minimum`) would let it admit what a client refuses.
        let paramsKeywords: Set<String> = ["type", "properties", "additionalProperties", "allOf", "dependentRequired"]
        let groupKeywords: Set<String> = ["required", "anyOf"]
        let propertyKeywords: Set<String> = ["type", "anyOf", "enum"]
        var problems: [String] = []
        func check(_ schema: Value, _ allowed: Set<String>, _ at: String) {
            let keys = Set(schema.objectValue?.keys.map { $0 } ?? [])
            for extra in keys.subtracting(allowed) { problems.append("\(at): \(extra)") }
        }
        for entry in OperationCatalog.snapshot().operations {
            let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
            guard let params = branch.objectValue?["properties"]?.objectValue?["params"] else { continue }
            check(params, paramsKeywords, entry.id)
            for group in params.objectValue?["allOf"]?.arrayValue ?? [] {
                check(group, groupKeywords, "\(entry.id) allOf")
                for alternative in group.objectValue?["anyOf"]?.arrayValue ?? [] {
                    check(alternative, ["required"], "\(entry.id) allOf anyOf")
                }
            }
            for (key, required) in params.objectValue?["dependentRequired"]?.objectValue ?? [:] {
                if required.arrayValue?.allSatisfy({ $0.stringValue != nil }) != true {
                    problems.append("\(entry.id) dependentRequired \(key): not a string array")
                }
            }
            for (key, property) in params.objectValue?["properties"]?.objectValue ?? [:] {
                check(property, propertyKeywords, "\(entry.id).\(key)")
                for option in property.objectValue?["anyOf"]?.arrayValue ?? [] {
                    check(option, ["type"], "\(entry.id).\(key) anyOf")
                }
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.sorted().joined(separator: "\n"))")
    }

    @Test("with an issued target reference, expected_name of any type is not read: the dispatcher takes the request and the schema admits it")
    func anIssuedReferenceTakesAnyExpectedName() async throws {
        // #1104 review R1: expected_name was declared a string on delete, duplicate and set_instrument,
        // while a request carrying a target_ref never reads it, so the schema refused requests the
        // server takes. Issue a reference for row 0 to exercise the top-level target_ref path.
        let registry = TargetRegistry()
        let snapshot = await registry.currentSnapshot
        let issued = try #require(await TrackReferenceIssuance.issue(
            for: [TrackState(id: 0, name: "Track 1", type: .audio), TrackState(id: 1, name: "Track 2", type: .audio)],
            registry: registry, snapshot: snapshot))
        let reference = try #require(issued.byTrackIndex[0]).rawValue
        let entries = OperationCatalog.snapshot().operations
        var problems: [String] = []
        for id in ["tracks.delete", "tracks.duplicate", "tracks.set_instrument"] {
            guard let spec = OperationRegistry.specs.first(where: { $0.id.rawValue == id }),
                  let entry = entries.first(where: { $0.id == id }) else {
                problems.append("\(id): not registered")
                continue
            }
            let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
            var base: [String: Value] = ["target_ref": .string(reference)]
            if id == "tracks.set_instrument" { base["path"] = .string("Bass/Electric Bass") }
            // The control: the reference alone reaches a channel, so the reference path is live here.
            let control = await Self.dispatch(spec, base, targetRegistry: registry)
            if !control.channelRan {
                problems.append("\(id) with the reference alone reached no channel: \(Self.describe(control))")
            }
            for value: Value in [.object([:]), .int(7), .array([])] {
                var request = base
                request["expected_name"] = value
                let outcome = await Self.dispatch(spec, request, targetRegistry: registry)
                if !outcome.channelRan {
                    problems.append("\(id) with expected_name \(value): \(Self.describe(outcome))")
                }
                if !Self.schemaAdmits(branch, request) {
                    problems.append("\(id) with expected_name \(value): the schema refuses it")
                }
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
    }

    /// The `type` / `anyOf` subset of JSON Schema the kinds use.
    private static func admits(_ schema: Value, _ value: Value) -> Bool {
        let object = schema.objectValue ?? [:]
        if object["anyOf"] == nil && object["type"] == nil {
            return true
        }
        if let anyOf = object["anyOf"]?.arrayValue {
            return anyOf.contains { admits($0, value) }
        }
        let types = object["type"]?.arrayValue?.compactMap(\.stringValue) ?? object["type"]?.stringValue.map { [$0] } ?? []
        return types.contains { type in
            switch (type, value) {
            case ("integer", .int): return true
            case ("integer", .double(let d)): return d.rounded() == d
            case ("number", .int), ("number", .double): return true
            case ("string", .string), ("boolean", .bool), ("object", .object), ("array", .array): return true
            default: return false
            }
        }
    }

    @Test("each kind's schema admits every shape its reader accepts, and each enforced sample")
    func schemasAdmitWhatTheReadersAccept() {
        // The shapes each helper reads (DispatcherSupport and the MIDI dispatcher's strictInt).
        let accepted: [ParamKind: [Value]] = [
            .integer: [.int(5), .double(5.0), .string("5")],
            .number: [.double(0.5), .int(1), .string("0.5")],
            .scalar: [.string("x"), .int(1), .double(1.5), .bool(true)],
            .string: [.string("x")],
            .boolean: [.bool(true), .bool(false)],
            .booleanLike: [.bool(true), .string("yes"), .int(1)],
            .object: [.object(["a": .int(1)])],
            .listOrString: [.array([.int(1)]), .string("1,2")],
            .array: [.array([])],
            .stringOrInteger: [.string("1/8"), .int(200)],
        ]
        var problems: [String] = []
        for (kind, values) in accepted {
            for value in values where !Self.admits(kind.schema, value) {
                problems.append("\(kind.rawValue) does not admit \(value)")
            }
            if Self.admits(kind.schema, kind.outsideValue) {
                problems.append("\(kind.rawValue) admits its own outside value \(kind.outsideValue)")
            }
        }
        for (id, contract) in OperationRegistry.parameterContracts {
            for (key, rule) in contract.params {
                if let kind = rule.kind, let sample = rule.sample, !Self.admits(kind.schema, sample) {
                    problems.append("\(id.rawValue).\(key): sample \(sample) is outside \(kind.rawValue)")
                }
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
    }

    @Test("the rich schema carries each enforced kind and each required group")
    func theSchemaCarriesTheContract() {
        let entries = OperationCatalog.snapshot().operations
        var problems: [String] = []
        for entry in entries {
            guard let id = OperationID(rawValue: entry.id), let contract = OperationRegistry.parameterContracts[id] else { continue }
            let branch = CommandSchemaProjection.branch(for: entry, strictParams: true)
            let params = branch.objectValue?["properties"]?.objectValue?["params"]?.objectValue
            let properties = params?["properties"]?.objectValue ?? [:]
            for (key, rule) in contract.params {
                let expected = rule.schema
                if properties[key] != expected {
                    problems.append("\(entry.id).\(key): schema \(String(describing: properties[key]))")
                }
            }
            let groups = params?["allOf"]?.arrayValue ?? []
            if groups.count != contract.required.count {
                problems.append("\(entry.id): \(groups.count) required groups in the schema, \(contract.required.count) in the contract")
            }
            let dependencies = params?["dependentRequired"]?.objectValue ?? [:]
            let expectedDependencies = Dictionary(uniqueKeysWithValues:
                contract.dependentRequired.map { key, companions in
                    (key, Value.array(companions.sorted().map { .string($0) }))
                }
            )
            if dependencies != expectedDependencies {
                problems.append("\(entry.id): dependent requirements differ from the contract")
            }
        }
        let held = problems.isEmpty
        #expect(held, "\(problems.joined(separator: "\n"))")
    }
}
}
