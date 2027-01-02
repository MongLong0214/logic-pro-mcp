@preconcurrency import ApplicationServices
import CryptoKit
import Foundation
import MCP

/// The native counterpart of retained canonical goals, including zero-write receiver KEEP. It is not a wire
/// token: only the retained capture supplies its process-local AX custody.
final class ApprovedSessionRepair: @unchecked Sendable {
    struct ApplyRequest: Sendable {
        let planID: String
        let digest: String
        let key: String

        private init(planID: String, digest: String, key: String) {
            self.planID = planID; self.digest = digest; self.key = key
        }

        static func parse(_ params: [String: Value]) -> ApplyRequest? {
            guard Set(params.keys) == ["plan_id", "digest", "confirmed", "idempotency_key"],
                  case .bool(true)? = params["confirmed"],
                  let id = params["plan_id"]?.stringValue, !id.isEmpty,
                  let digest = params["digest"]?.stringValue, digest.utf8.count == 64,
                  let key = try? SagaWire.idempotencyKey(from: ["idempotency_key": params["idempotency_key"] ?? .null]) else { return nil }
            return .init(planID: id, digest: digest, key: key)
        }

        static func refusal() -> CallTool.Result {
            toolInvalidParamsResult("apply_session_repair requires the exact retained plan_id and digest, confirmed:true, and an idempotency_key", extras: ["write_attempted": false])
        }
    }

    @TaskLocal static var current: ApprovedSessionRepair?
    @TaskLocal static var outputLeafPermission: (@Sendable (AXUIElement) -> Bool)?
    private struct MixerTask: Sendable {
        let before: Bool
        let desired: Bool
        let binding: SessionPopulationObservation.PresentationBinding
    }
    private struct NameGoal: Sendable {
        let reference: TargetReference
        let mixerRef: TargetReference?
        let before: String
        let name: String
        let binding: AXTrackBinding.Binding
    }
    private struct SortTask: Sendable {
        let policy: ProjectSessionAudit.IntentSort
        let before: [String]
        let rows: [TrackState]
        let binding: SessionPopulationObservation.PresentationBinding
        let snapshot: TargetRegistrySnapshot
    }
    private struct OutputTask: Sendable {
        let reference: TargetReference
        let mixerRef: TargetReference
        let pair: AccessibilityChannel.HeldSelectionAssociation.Pair
        let before: OutputAssignment
        let desired: OutputAssignment
        let capture: SessionPopulationObservation.Capture
        let handle: String

        var creationBus: Int? = nil

        var inventory: [Value] {
            guard let creationBus else { return [] }
            return [.object(["kind": .string("aux"), "input_bus": .int(creationBus),
                "created_by": .string("output_" + handle), "handle": .string("new:aux_bus_\(creationBus)")])]
        }

        var prerequisiteBuses: [Int] {
            if creationBus != nil { return [] } // proved by the All-view allocation preview
            var numbers: [Int] = []
            for assignment in [before, desired] {
                if case .bus(let number) = assignment, !numbers.contains(number) { numbers.append(number) }
            }
            return numbers
        }
    }
    private struct SendTask: Sendable {
        let reference: TargetReference
        let mixerRef: TargetReference
        let pair: AccessibilityChannel.HeldSelectionAssociation.Pair
        let control: AXLogicProElements.AssignedSendMenuControl
        let ordinal: Int
        let before: OutputAssignment
        let desired: OutputAssignment?
        let footprint: [SendSlotObservation]
        let capture: SessionPopulationObservation.Capture
        let goalID: String
        let handle: String
    }
    private struct InputTask: Sendable {
        let reference: TargetReference
        let mixerRef: TargetReference
        let pair: AccessibilityChannel.HeldSelectionAssociation.Pair
        let control: AXMixerInputSlotBinding
        let before: Int
        let desired: Int
        let sink: OutputAssignment
        let capture: SessionPopulationObservation.Capture
        let handle: String
    }

    /// Name protection observes the input's checked sink; this adds no output goal or writer.
    private var nameFootprintTask: OutputTask? {
        if let outputTask { return outputTask }
        guard let input = inputTask, !changedNameGoals.isEmpty else { return nil }
        return .init(reference: input.reference, mixerRef: input.mixerRef, pair: input.pair,
            before: input.sink, desired: input.sink, capture: input.capture, handle: input.handle)
    }
    private struct ReceiverKeep: Sendable {
        let bus: Int
        let reference: TargetReference
        let input: AXMixerInputSlotBinding
        let label: AXMixerTypeLabelBinding
        let presentation: SessionPopulationObservation.PresentationBinding
        let pair: AccessibilityChannel.HeldSelectionAssociation.Pair?
    }
    private struct ReceiverRenewal: Sendable {
        let source: AccessibilityChannel.OriginalHeaderSourceRenewal
        let input: AXMixerInputSlotBinding
        let label: AXMixerTypeLabelBinding
    }
    private struct CapturedGoals: Sendable {
        let projectRef: TargetReference
        let document: String
        let mixer: MixerTask?
        let names: [NameGoal]
        let renameCapture: SessionPopulationObservation.Capture?
        var selectionOrigin: AXTrackBinding.Binding? = nil
        var sort: SortTask? = nil
        var output: OutputTask? = nil
        var send: SendTask? = nil
        var input: InputTask? = nil
        var receivers: [ReceiverKeep] = []
    }

    /// One singleton Bus goal on an independently checked local sink.
    /// Retain the actual control; an equal label on a replacement is not this task.
    private static func capturedInput(policy: ProjectSessionAudit.IntentPolicy,
        names: [ProjectSessionAudit.ApprovedName], source: SessionPopulationObservation.Capture,
        request: SessionPopulationObservation.Request) -> InputTask? {
        guard FeatureFlags.adr002TargetRef, FeatureFlags.adr004MutationSaga,
              names.count <= 1, policy.targets.count == 1, policy.inputs.count == 1,
              policy.outputs.count <= 1, policy.sends.isEmpty, policy.roles.isEmpty,
              policy.receivers.isEmpty, policy.protectedPaths.isEmpty,
              policy.trackSort == nil, policy.mixerVisible == nil,
              let target = policy.targets.first, target.mixerRef == nil,
              names.allSatisfy({ $0.target == target.handle }),
              let input = policy.inputs.first, input.target == target.handle,
              OutputAssignment.busNumbers.contains(input.bus), request.canProposeRouting,
              Set([SessionPopulationObservation.Domain.tracks, .strips, .associations, .routing]).isSubset(of: request.domains),
              source.before == source.after, source.referencesEnabled, !source.referencesStale,
              source.requestedProjectMatches != false, !source.before.axOccluded,
              case .issued(let project)? = source.projectIssuance, policy.projectRef == project,
              let fresh = source.freshPopulation, fresh.stable, fresh.namingSelectionPreserved,
              let refs = source.issued, case .located(let index) = ProjectSessionAudit.locate(target.trackRef, in: refs),
              source.tracks.allSatisfy({ $0.selectionReadback != nil }),
              source.tracks.filter({ $0.selectionReadback == true }).count == 1 else { return nil }
        let rows = source.tracks.filter { $0.id == index }
        guard rows.count == 1, let row = rows.first, row.selectionReadback == true,
              let track = row.physicalBinding, track.exposure?.hasEnded != true,
              let path = source.project.filePath, track.projectPath?.utf8.elementsEqual(path.utf8) == true else { return nil }
        let pairs = fresh.selectionAssociations.filter { $0.track.matches(track) }
        guard pairs.count == 1, let pair = pairs.first,
              fresh.selectionAssociations.filter({ $0.strip.matches(pair.strip) }).count == 1,
              CFEqual(pair.track.window, pair.strip.window),
              pair.track.document.utf8.elementsEqual(pair.strip.document.utf8) else { return nil }
        let strips = source.channelStrips.indices.filter { source.channelStrips[$0].physicalBinding?.matches(pair.strip) == true }
        let checked = fresh.checkedInputs.filter { $0.receiver.matches(pair.strip) }
        let outputs = fresh.checkedOutputs.filter { $0.source.matches(pair.strip) && $0.sendOrdinal == nil }
        guard strips.count == 1, let stripIndex = strips.first, let mixerRef = source.mixerReference(at: stripIndex),
              case .bus(let before)? = proposedInput(source.channelStrips[stripIndex], held: checked, passive: request.inspectionReport),
              OutputAssignment.busNumbers.contains(before),
              let control = source.channelStrips[stripIndex].inputSlotBinding, control.owner.matches(pair.strip),
              let sink = proposedOutput(source.channelStrips[stripIndex], checked: outputs, passive: request.inspectionReport),
              localAssignmentForBefore(sink) != nil,
              source.channelStrips.allSatisfy({ strip in
                  guard let owner = strip.physicalBinding, let sends = strip.sendSlots else { return false }
                  if !request.inspectionReport || owner.matches(pair.strip) {
                      guard strip.name != nil, strip.nameReadError == nil,
                            strip.volumeReadback != nil, strip.panReadback != nil,
                            strip.pluginsSource == "ax", strip.pluginsReadError == nil, strip.pluginsFullyObserved == true,
                            let observedInput = strip.inputObservation, observedInput.state != .unreadable else { return false }
                  }
                  // Only a zero-write matching goal may preserve an occupied peer.
                  // Raw display/level/bypass observations are a protected baseline,
                  // never a Send destination, routing edge or writer capability.
                  let matchingReadOnlyPeer = before == input.bus && policy.outputs.isEmpty
                      && names.allSatisfy({ $0.name.utf8.elementsEqual(row.name.utf8) })
                      && !owner.matches(pair.strip)
                  guard sends.allSatisfy({ slot in
                      if slot.state == .observedEmpty { return true }
                      guard matchingReadOnlyPeer, slot.state == .occupiedUnknownDestination,
                            let display = slot.destinationDisplay, !display.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            let raw = slot.levelRaw, raw.isFinite,
                            let description = slot.levelDescription, !description.isEmpty,
                            slot.bypassed != nil else { return false }
                      return true
                  }) else { return false }
                  return source.channelStrips.filter { $0.physicalBinding?.matches(owner) == true }.count == 1
              }) else { return nil }
        if !policy.outputs.isEmpty {
            // A matching input remains a read-only goal beside one actual direct-output
            // change. Both tasks come from this capture's exact same native pair.
            guard names.isEmpty, before == input.bus,
                  let output = capturedOutput(policy: policy, names: names, source: source, request: request),
                  output.before != output.desired, output.before == sink,
                  output.reference == target.trackRef, output.mixerRef == mixerRef,
                  output.pair.track.matches(pair.track), output.pair.strip.matches(pair.strip) else { return nil }
        }
        if let name = names.first {
            if !row.name.utf8.elementsEqual(name.name.utf8) {
                guard ExactTrackNameAdapter.hasCapturedCoupledFootprint(.init(projectReference: project,
                    targetReference: target.trackRef, expectedBefore: row.name, desiredAfter: name.name), capture: source)
                else { return nil }
            }
        }
        return .init(reference: target.trackRef, mixerRef: mixerRef, pair: pair, control: control,
            before: before, desired: input.bus, sink: sink, capture: source, handle: target.handle)
    }

    static func capturedInputStep(policy: ProjectSessionAudit.IntentPolicy,
        names: [ProjectSessionAudit.ApprovedName], source: SessionPopulationObservation.Capture,
        request: SessionPopulationObservation.Request) -> Value? {
        guard let task = capturedInput(policy: policy, names: names, source: source, request: request),
              task.before != task.desired,
              let capturedName = source.tracks.first(where: { $0.physicalBinding?.matches(task.pair.track) == true })?.name
        else { return nil }
        return .object(["id": .string("input_" + task.handle), "kind": .string("input_assignment"),
            "target_ref": .string(task.reference.rawValue), "mixer_ref": .string(task.mixerRef.rawValue),
            "before": assignmentValue(.bus(task.before)), "after": assignmentValue(.bus(task.desired)),
            "dependencies": .array(names.filter { !$0.name.utf8.elementsEqual(capturedName.utf8) }
                .map { .string("name_" + $0.target) }), "blocked_reasons": .array([]),
            "required_invariants": .array(["captured_track_strip_pair", "original_input_control",
                "local_strip_footprint", "checked_input_readback", "conditional_owned_input_inverse"].map(Value.string))])
    }

    static func capturedMatchingInputID(policy: ProjectSessionAudit.IntentPolicy,
        names: [ProjectSessionAudit.ApprovedName], source: SessionPopulationObservation.Capture,
        request: SessionPopulationObservation.Request) -> String? {
        guard let task = capturedInput(policy: policy, names: names, source: source, request: request),
              task.before == task.desired else { return nil }
        return "input_" + task.handle
    }

    /// Positive own-control facts only. This does not enumerate every receiver of a bus.
    private static func capturedReceiverKeeps(policy: ProjectSessionAudit.IntentPolicy,
        source: SessionPopulationObservation.Capture,
        request: SessionPopulationObservation.Request) -> [ReceiverKeep]? {
        guard FeatureFlags.adr002TargetRef, FeatureFlags.adr004MutationSaga,
              !policy.receivers.isEmpty, policy.receivers.values.allSatisfy({ $0 == .keep }),
              policy.targets.isEmpty, policy.roles.isEmpty, policy.outputs.isEmpty, policy.sends.isEmpty,
              policy.protectedPaths.isEmpty, policy.mixerVisible == nil, policy.trackSort == nil,
              request.canProposeRouting, Set([SessionPopulationObservation.Domain.strips, .routing]).isSubset(of: request.domains),
              source.before == source.after, source.referencesEnabled, !source.referencesStale,
              source.requestedProjectMatches != false, !source.before.axOccluded,
              case .issued(let project)? = source.projectIssuance, policy.projectRef == project,
              let fresh = source.freshPopulation, fresh.stable,
              fresh.uiEffects.projectStateRestored || (request.inspectionReport && fresh.namingSelectionPreserved),
              let presentation = fresh.presentationBinding, let path = source.project.filePath,
              URL(string: presentation.document)?.path == path else { return nil }
        var goals: [ReceiverKeep] = []
        for bus in policy.receivers.keys.sorted() {
            guard OutputAssignment.busNumbers.contains(bus) else { return nil }
            let beforeCount = goals.count
            for (row, strip) in source.channelStrips.enumerated() {
                guard let owner = strip.physicalBinding else { continue }
                let checked = fresh.checkedInputs.filter { $0.receiver.matches(owner) }
                guard proposedInput(strip, held: checked, passive: request.inspectionReport) == .bus(bus),
                      SessionPopulationObservation.reportedTypeLabel(of: strip, capture: source)?.observesAux == true else { continue }
                guard let label = strip.typeLabelBinding,
                      let input = strip.inputSlotBinding, input.owner.matches(owner),
                      let observedInput = strip.inputObservation, observedInput.state == .observedSource,
                      observedInput.source?.utf8.elementsEqual(input.source.utf8) == true,
                      let mixer = presentation.mixer,
                      CFEqual(presentation.window, owner.window), CFEqual(mixer, owner.mixer),
                      presentation.document.utf8.elementsEqual(owner.document.utf8),
                      fresh.strips?.filter({ $0.typeLabelBinding?.matches(label) == true
                          && $0.inputSlotBinding?.matches(input) == true }).count == 1,
                      let reference = source.mixerReference(at: row),
                      !goals.contains(where: { $0.reference == reference || $0.input.owner.matches(owner) }) else { return nil }
                let pairs = fresh.selectionAssociations.filter { $0.strip.matches(owner) }
                let pair = pairs.count == 1 && fresh.selectionAssociations.filter { candidate in
                    pairs.first.map { candidate.track.matches($0.track) } ?? false
                }.count == 1 ? pairs.first : nil
                goals.append(.init(bus: bus, reference: reference, input: input, label: label,
                    presentation: presentation, pair: pair))
            }
            guard goals.count > beforeCount else { return nil }
        }
        return goals.sorted { $0.bus == $1.bus ? $0.reference.rawValue < $1.reference.rawValue : $0.bus < $1.bus }
    }

    static func capturedReceiverKeepObservations(policy: ProjectSessionAudit.IntentPolicy,
        source: SessionPopulationObservation.Capture, request: SessionPopulationObservation.Request) -> [Value]? {
        guard let goals = capturedReceiverKeeps(policy: policy, source: source, request: request) else { return nil }
        return policy.receivers.keys.sorted().map { bus in
            .object(["bus": .int(bus), "state": .string("observed"),
                "scope": .string("approved_observed_receivers"), "exhaustive": .bool(false),
                "namespace_availability": .string("not_observed"),
                "candidates": .array(goals.filter { $0.bus == bus }.map { goal in
                    .object(["node_id": .string(goal.reference.rawValue), "target_ref": .string(goal.reference.rawValue),
                        "observed_type_label": .string(goal.label.label)])
                })])
        }
    }

    private static func localAssignment(_ destination: ProjectSessionAudit.IntentMainOutput) -> OutputAssignment? {
        switch destination {
        case .physical(let first, let second): return .physical(first, second)
        case .stereoOutput: return .stereoOutput
        case .bus(let number): return .bus(number)
        case .noOutput: return .noOutput
        }
    }

    private static func assignmentValue(_ assignment: OutputAssignment) -> Value {
        switch assignment {
        case .physical(let first, let second): return .object(["kind": .string("physical"), "ports": .array([.int(first), .int(second)])])
        case .stereoOutput: return .object(["kind": .string("stereo_output")])
        case .bus(let number): return .object(["kind": .string("bus"), "number": .int(number)])
        case .noOutput: return .object(["kind": .string("no_output")])
        }
    }

    // A display is the proposed before-value only. The writer must still
    // independently prove it from the exact control before choosing a leaf.
    static func proposedOutput(_ row: ChannelStripState,
        checked: [SessionPopulationObservation.HeldCheckedOutput], passive: Bool) -> OutputAssignment? {
        if !checked.isEmpty { return checked.count == 1 ? checked.first?.assignment : nil }
        guard passive, row.outputObservation?.state == .observedDestination, let label = row.outputObservation?.destination else { return nil }
        return OutputAssignment.observed(slotLabel: label)
    }

    static func unreadAllocationRows(_ rows: [ChannelStripState]) -> [String] {
        rows.compactMap { row in
            guard let input = row.inputObservation, input.state != .unreadable else {
                return row.name ?? "strip #\(row.trackIndex)"
            }
            return nil
        }
    }

    private static func proposedInput(_ row: ChannelStripState,
        held: [SessionPopulationObservation.HeldCheckedInput], passive: Bool = true) -> InputAssignment? {
        if !held.isEmpty { return held.count == 1 ? held.first?.assignment : nil }
        guard passive, let slot = row.inputSlotBinding,
              row.inputObservation?.state == .observedSource,
              row.inputObservation?.source?.utf8.elementsEqual(slot.source.utf8) == true else { return nil }
        return InputAssignment.classifiedMenuTitle(slot.source)
    }

    /// A local direct-output contract, not a complete routing-graph claim. All observations
    /// are immutable facts from the same request; execution still renews their physical custody.
    private static func capturedOutput(policy: ProjectSessionAudit.IntentPolicy, names: [ProjectSessionAudit.ApprovedName],
                                       source: SessionPopulationObservation.Capture,
                                       request: SessionPopulationObservation.Request) -> OutputTask? {
        guard FeatureFlags.adr002TargetRef, FeatureFlags.adr004MutationSaga,
              policy.targets.count == 1, policy.outputs.count == 1,
              policy.roles.isEmpty, policy.sends.count <= 1, policy.receivers.count <= 1, policy.protectedPaths.isEmpty,
              policy.trackSort == nil, policy.mixerVisible == nil,
              let target = policy.targets.first, target.mixerRef == nil,
              names.isEmpty || (names.count == 1 && names.first?.target == target.handle),
              let output = policy.outputs.first, output.subject == .target(target.handle),
              let desired = localAssignment(output.destination), request.canProposeRouting,
              Set([SessionPopulationObservation.Domain.tracks, .strips, .associations, .routing]).isSubset(of: request.domains),
              source.before == source.after, source.referencesEnabled, !source.referencesStale,
              source.requestedProjectMatches != false, !source.before.axOccluded,
              case .issued(let project)? = source.projectIssuance, policy.projectRef == project,
              let fresh = source.freshPopulation, fresh.stable, fresh.namingSelectionPreserved,
              let refs = source.issued, case .located(let index) = ProjectSessionAudit.locate(target.trackRef, in: refs),
              source.tracks.allSatisfy({ $0.selectionReadback != nil }),
              source.tracks.filter({ $0.selectionReadback == true }).count == 1 else { return nil }
        let rows = source.tracks.filter { $0.id == index }
        guard rows.count == 1, let row = rows.first, row.selectionReadback == true,
              let track = row.physicalBinding, track.exposure?.hasEnded != true,
              let path = source.project.filePath, track.projectPath?.utf8.elementsEqual(path.utf8) == true else { return nil }
        let pairs = fresh.selectionAssociations.filter { $0.track.matches(track) }
        guard pairs.count == 1, let pair = pairs.first,
              fresh.selectionAssociations.filter({ $0.strip.matches(pair.strip) }).count == 1,
              CFEqual(pair.track.window, pair.strip.window),
              pair.track.document.utf8.elementsEqual(pair.strip.document.utf8) else { return nil }
        let strips = source.channelStrips.indices.filter { source.channelStrips[$0].physicalBinding?.matches(pair.strip) == true }
        let checked = fresh.checkedOutputs.filter { $0.source.matches(pair.strip) && $0.sendOrdinal == nil }
        guard strips.count == 1, let stripIndex = strips.first, let mixerRef = source.mixerReference(at: stripIndex),
              let before = proposedOutput(source.channelStrips[stripIndex], checked: checked, passive: request.inspectionReport) else { return nil }
        // A mixed plan must retain the exact occupied Send on this source.
        // The approved allocation, if any, is independently admitted below.
        let combinedOccupiedSend: Bool
        if let send = policy.sends.first {
            let allocating = policy.receivers.count == 1 && names.count == 1
                && capturedSend(policy: policy, names: names, source: source, request: request) != nil
            combinedOccupiedSend = (names.isEmpty || allocating) && policy.inputs.isEmpty
                && send.target == target.handle && send.observedOrdinal != nil
                && localAssignmentForBefore(before) != nil
                && (localAssignmentForBefore(desired) != nil || allocating)
                && before != desired
        } else { combinedOccupiedSend = false }
        guard policy.sends.isEmpty || combinedOccupiedSend else { return nil }
        let creationBus: Int?
        if let (bus, receiver) = policy.receivers.first {
            guard request.scope == .wholeProject, fresh.hiddenTracksShown == true,
                  fresh.mixerPresentation?.mode == "all", fresh.mixerPresentation?.typeFilters.count == 8,
                  fresh.mixerPresentation?.typeFilters.values.allSatisfy({ $0 == true }) == true,
                  (request.inspectionReport || fresh.ownedMixerSelectedPopulation.map({ membership in
                      membership.count == source.channelStrips.count && zip(source.channelStrips, membership).allSatisfy {
                          $0.physicalBinding?.matches($1) == true
                      }
                  }) == true),
                  unreadAllocationRows(source.channelStrips).isEmpty,
                  receiver == .new, desired == .bus(bus), OutputAssignment.busNumbers.contains(bus),
                  (policy.sends.isEmpty || combinedOccupiedSend), policy.inputs.isEmpty, localAssignmentForBefore(before) != nil,
                  (checked.isEmpty && request.inspectionReport) || (checked.first?.allocationCandidates?.contains(bus) == true
                    && checked.first?.observedBusNumbers.map({ $0.contains(bus) && Set($0).count == $0.count }) == true),
                  !fresh.checkedOutputs.contains(where: { $0.assignment == .bus(bus) }),
                  !source.channelStrips.contains(where: { strip in
                      if let label = strip.inputObservation?.source, AuxBus.number(label) == bus { return true }
                      if let label = strip.outputObservation?.destination, AuxBus.number(label) == bus { return true }
                      if SessionPopulationObservation.reportedCheckedInput(of: strip, capture: source,
                          qualified: true)?.number == bus { return true }
                      return strip.sendSlots?.contains(where: { $0.destinationDisplay.flatMap(AuxBus.sendNumber) == bus }) == true
                  }) else { return nil }
            creationBus = bus
        } else { creationBus = nil }
        let busDeparture: Bool
        if case .bus(let number) = before {
            busDeparture = OutputAssignment.busNumbers.contains(number) && names.isEmpty && policy.inputs.isEmpty
                && localAssignmentForBefore(desired) != nil
                && capturedExistingBusPrerequisites(number, source: source, sourceIndex: stripIndex)
        } else { busDeparture = false }
        let busArrival: Bool
        if case .bus(let number) = desired {
            busArrival = OutputAssignment.busNumbers.contains(number)
                && (names.isEmpty || creationBus == number) && policy.inputs.isEmpty
                && localAssignmentForBefore(before) != nil
                && (creationBus == number || capturedExistingBusPrerequisites(number, source: source, sourceIndex: stripIndex))
        } else { busArrival = false }
        let busReplacement: Bool
        if case .bus(let old) = before, case .bus(let new) = desired {
            busReplacement = old != new && OutputAssignment.busNumbers.contains(old)
                && OutputAssignment.busNumbers.contains(new) && names.isEmpty && policy.inputs.isEmpty
                && capturedExistingBusPrerequisites(old, source: source, sourceIndex: stripIndex)
                && capturedExistingBusPrerequisites(new, source: source, sourceIndex: stripIndex)
        } else { busReplacement = false }
        guard localAssignmentForBefore(before) != nil || before == .noOutput || busDeparture || busReplacement,
              localAssignmentForBefore(desired) != nil || desired == .noOutput || busArrival || busReplacement,
              // No Output is initially one output-only task. In particular,
              // it does not expand the shared physical/stereo input-sink
              // contract or admit a preliminary name write in a mixed plan.
              (before != .noOutput && desired != .noOutput)
                || (names.isEmpty && policy.inputs.isEmpty
                    && ((before == .stereoOutput && desired == .noOutput)
                        || (before == .noOutput && desired == .stereoOutput))),
              source.channelStrips.allSatisfy({ strip in
                  guard let binding = strip.physicalBinding, strip.name != nil, strip.nameReadError == nil,
                        strip.volumeReadback != nil, strip.panReadback != nil,
                        strip.pluginsSource == "ax", strip.pluginsReadError == nil, strip.pluginsFullyObserved == true else { return false }
                  // Only route coverage is target-specific. The writer preserves
                  // these scalar and plug-in observations on every strip.
                  if request.inspectionReport, creationBus == nil, !binding.matches(pair.strip) { return true }
                  guard let input = strip.inputObservation, input.state != .unreadable,
                        let sends = strip.sendSlots else { return false }
                  if binding.matches(pair.strip) {
                      if combinedOccupiedSend, let intent = policy.sends.first,
                         let ordinal = intent.observedOrdinal {
                          guard sends.count >= 2,
                                sends.filter({ $0.state == .observedEmpty }).count == sends.count - 1,
                                let occupied = sends.first(where: { $0.state == .occupiedUnknownDestination }),
                                occupied.ordinal == ordinal, occupied.levelRaw?.isFinite == true,
                                occupied.bypassed != nil, occupied.destinationDisplay?.isEmpty == false else { return false }
                      } else {
                          guard sends.allSatisfy({ $0.state == .observedEmpty }) else { return false }
                      }
                  } else {
                      // Peers are preserved observations, not destinations or writer targets.
                      // Unknown endpoint identity is honest; an unread level/display/bypass is
                      // not a complete peer baseline, nor is an ambiguous multi-knob run.
                      if creationBus != nil {
                          return strip.sendEvidence?.isComplete == true
                              && source.channelStrips.filter({ $0.physicalBinding?.matches(binding) == true }).count == 1
                      }
                      guard sends.allSatisfy({ send in
                          send.state == .observedEmpty || (send.state == .occupiedUnknownDestination
                              && send.levelRaw?.isFinite == true && send.bypassed != nil
                              && send.destinationDisplay?.isEmpty == false)
                      }) else { return false }
                  }
                  return source.channelStrips.filter { $0.physicalBinding?.matches(binding) == true }.count == 1
              }) else { return nil }
        return .init(reference: target.trackRef, mixerRef: mixerRef, pair: pair, before: before, desired: desired,
            capture: source, handle: target.handle, creationBus: creationBus)
    }

    private static func localAssignmentForBefore(_ assignment: OutputAssignment) -> OutputAssignment? {
        switch assignment { case .physical, .stereoOutput: return assignment; default: return nil }
    }

    private static func capturedExistingBusPrerequisites(_ bus: Int, source: SessionPopulationObservation.Capture,
                                                    sourceIndex: Int) -> Bool {
        func input(_ strip: ChannelStripState) -> AXLogicProElements.InputSlotReading {
            guard let observation = strip.inputObservation else { return .unreadable }
            switch observation.state {
            case .unreadable: return .unreadable
            case .noSlot:
                return observation.source == nil && strip.inputSlotBinding == nil ? .noSlot : .unreadable
            case .observedSource:
                guard let label = observation.source, let owner = strip.physicalBinding,
                      let binding = strip.inputSlotBinding, binding.owner.matches(owner),
                      binding.source.utf8.elementsEqual(label.utf8) else { return .unreadable }
                return .source(label)
            }
        }
        let own = input(source.channelStrips[sourceIndex])
        guard own != .unreadable else { return false }
        // Require a physical input proposal here. Execution checks the
        // original native input before admitting the Bus change.
        if case .source(let label) = own {
            guard RoutingGraphPublication.classifyOutputLabel(label).0 != .bus,
                  let owner = source.channelStrips[sourceIndex].physicalBinding,
                  case .physical? = proposedInput(source.channelStrips[sourceIndex],
                    held: source.freshPopulation?.checkedInputs.filter { $0.receiver.matches(owner) } ?? []) else { return false }
        }
        return source.channelStrips.enumerated().contains { index, strip in
            guard index != sourceIndex, case .source(let label) = input(strip) else { return false }
            let (kind, number) = RoutingGraphPublication.classifyOutputLabel(label)
            guard kind == .bus && number == bus else { return false }
            // A captured checked contradiction cannot be overridden by its
            // caption. Unpaired peers are checked before the first write below.
            guard source.freshPopulation?.checkedInputs.contains(where: {
                strip.physicalBinding?.matches($0.receiver) == true
            }) == true else { return true }
            let checked = SessionPopulationObservation.reportedCheckedInput(of: strip, capture: source, qualified: true)
            return checked?.kind == "bus" && checked?.number == bus
        }
    }

    private static func capturedExistingSendBusChange(before: OutputAssignment, desired: OutputAssignment?,
        source: SessionPopulationObservation.Capture, sourceIndex: Int) -> Bool {
        guard case .bus(let original) = before,
              OutputAssignment.busNumbers.contains(original) else { return false }
        if desired == .stereoOutput {
            return capturedExistingBusPrerequisites(original, source: source, sourceIndex: sourceIndex)
        }
        guard case .bus(let requested)? = desired, original != requested,
              OutputAssignment.busNumbers.contains(requested) else { return false }
        return capturedExistingBusPrerequisites(original, source: source, sourceIndex: sourceIndex)
            && capturedExistingBusPrerequisites(requested, source: source, sourceIndex: sourceIndex)
    }

    static func supportsCapturedSendDirection(before: OutputAssignment, after: OutputAssignment) -> Bool {
        // Fresh scalar ownership does not supply canonical receiver/input prerequisites.
        if case .bus = before, after == .stereoOutput { return false }
        return AccessibilityChannel.supportsOccupiedSendChange(before: before, after: after)
    }

    /// Removal and typed local output endpoints need no receiver allocation. The ordinal
    /// selects this capture's original native control, which execution must still prove current.
    private static func capturedSend(policy: ProjectSessionAudit.IntentPolicy,
        names: [ProjectSessionAudit.ApprovedName], source: SessionPopulationObservation.Capture,
        request: SessionPopulationObservation.Request) -> SendTask? {
        guard FeatureFlags.adr002TargetRef, FeatureFlags.adr004MutationSaga,
              names.count <= 1, policy.targets.count == 1, policy.sends.count == 1,
              policy.roles.isEmpty, policy.outputs.count <= 1,
              policy.receivers.isEmpty || (policy.outputs.count == 1 && policy.receivers.count == 1 && names.count == 1),
              policy.protectedPaths.isEmpty, policy.trackSort == nil, policy.mixerVisible == nil,
              let target = policy.targets.first, target.mixerRef == nil,
              let intent = policy.sends.first, intent.target == target.handle,
              intent.isRemoval || intent.localOutput != nil || intent.bus != nil,
              let ordinal = intent.observedOrdinal, ordinal >= 0,
              request.canProposeRouting,
              Set([SessionPopulationObservation.Domain.tracks, .strips, .associations, .routing]).isSubset(of: request.domains),
              source.before == source.after, source.referencesEnabled, !source.referencesStale,
              source.requestedProjectMatches != false, !source.before.axOccluded,
              case .issued(let project)? = source.projectIssuance, policy.projectRef == project,
              let fresh = source.freshPopulation, fresh.stable, fresh.namingSelectionPreserved,
              let refs = source.issued, case .located(let index) = ProjectSessionAudit.locate(target.trackRef, in: refs),
              source.tracks.filter({ $0.id == index }).count == 1,
              let track = source.tracks.first(where: { $0.id == index })?.physicalBinding,
              track.exposure?.hasEnded != true, let path = source.project.filePath,
              track.projectPath?.utf8.elementsEqual(path.utf8) == true else { return nil }
        let pairs = fresh.selectionAssociations.filter { $0.track.matches(track) }
        guard pairs.count == 1, let pair = pairs.first,
              fresh.selectionAssociations.filter({ $0.strip.matches(pair.strip) }).count == 1,
              CFEqual(pair.track.window, pair.strip.window),
              pair.track.document.utf8.elementsEqual(pair.strip.document.utf8) else { return nil }
        let rows = source.channelStrips.indices.filter { source.channelStrips[$0].physicalBinding?.matches(pair.strip) == true }
        let checked = fresh.checkedOutputs.filter { $0.source.matches(pair.strip) && $0.sendOrdinal == ordinal }
        let desired = intent.localOutput ?? intent.bus.map(OutputAssignment.bus)
        guard rows.count == 1, let row = rows.first, let mixerRef = source.mixerReference(at: row),
              let slots = source.channelStrips[row].sendSlots,
              let occupied = slots.first(where: { $0.ordinal == ordinal && $0.state == .occupiedUnknownDestination })
        else { return nil }
        let assignment: OutputAssignment
        let control: AXLogicProElements.AssignedSendMenuControl
        if checked.isEmpty && request.inspectionReport {
            let controls = source.channelStrips[row].assignedSendControls
            let hits = controls.filter { $0.ordinal == ordinal }
            guard hits.count == 1, let held = hits.first,
                  controls.filter({ CFEqual($0.list, held.list) }).count == 1,
                  let label = occupied.destinationDisplay,
                  let value = AuxBus.sendNumber(label).map(OutputAssignment.bus) ?? OutputAssignment.observed(slotLabel: label)
            else { return nil }
            assignment = value
            control = held
        } else {
            guard checked.count == 1, let read = checked.first, let held = read.sendControl,
                  AXLocalePolicy.isOnlyPostFader(read.sendNonRoutingChecks) else { return nil }
            assignment = read.assignment
            control = held
        }
        if let output = policy.outputs.first {
            let checkedMain = fresh.checkedOutputs.filter { $0.source.matches(pair.strip) && $0.sendOrdinal == nil }
            let allocating: Bool
            if case .bus(let bus)? = localAssignment(output.destination), policy.receivers[bus] == .new,
               case .bus(let old) = assignment, case .bus(let new)? = desired {
                allocating = names.count == 1 && old != new && old != bus && new != bus
            } else { allocating = false }
            guard (names.isEmpty || allocating), policy.inputs.isEmpty,
                  output.subject == .target(target.handle),
                  let desiredOutput = localAssignment(output.destination),
                  localAssignmentForBefore(desiredOutput) != nil || allocating,
                  let beforeOutput = proposedOutput(source.channelStrips[row], checked: checkedMain, passive: request.inspectionReport),
                  localAssignmentForBefore(beforeOutput) != nil,
                  beforeOutput != desiredOutput else { return nil }
        }
        let namedBusReplacement: Bool
        if case .bus(let before) = assignment, case .bus(let after)? = desired {
            namedBusReplacement = names.count == 1 && before != after
        } else { namedBusReplacement = false }
        let capturedBusChange = (names.isEmpty || namedBusReplacement) && policy.inputs.isEmpty
            && capturedExistingSendBusChange(before: assignment, desired: desired,
                source: source, sourceIndex: row)
        guard
              // Each involved Bus retains its positive existing receiver proof.
              // A source name also needs its exact coupled footprint below.
              intent.bus == nil || ((names.isEmpty || namedBusReplacement) && policy.inputs.isEmpty
                && (assignment == desired || capturedBusChange)),
              desired.map({ assignment == $0 || supportsCapturedSendDirection(before: assignment, after: $0)
                || capturedBusChange })
                ?? (intent.isRemoval && assignment == .stereoOutput),
              control.ordinal == ordinal, slots.count >= 2,
              slots.filter({ $0.state == .observedEmpty }).count == slots.count - 1,
              occupied.ordinal == ordinal, occupied.levelRaw == 0, occupied.bypassed == false else { return nil }
        if let name = names.first {
            guard name.target == target.handle, let desired,
                  intent.localOutput != nil || namedBusReplacement,
                  desired != assignment,
                  let row = source.tracks.first(where: { $0.physicalBinding?.matches(pair.track) == true }),
                  !row.name.utf8.elementsEqual(name.name.utf8),
                  ExactTrackNameAdapter.hasCapturedCoupledFootprint(.init(projectReference: project,
                    targetReference: target.trackRef, expectedBefore: row.name, desiredAfter: name.name),
                    capture: source) else { return nil }
        }
        return .init(reference: target.trackRef, mixerRef: mixerRef, pair: pair,
            control: control, ordinal: ordinal, before: assignment, desired: desired,
            footprint: slots, capture: source, goalID: "send.target.\(intent.target).\(intent.selectorID)", handle: target.handle)
    }

    static func capturedMatchingSendID(policy: ProjectSessionAudit.IntentPolicy,
        names: [ProjectSessionAudit.ApprovedName], source: SessionPopulationObservation.Capture,
        request: SessionPopulationObservation.Request) -> String? {
        guard let task = capturedSend(policy: policy, names: names, source: source, request: request),
              task.desired == task.before else { return nil }
        return task.goalID
    }

    static func capturedSendStep(policy: ProjectSessionAudit.IntentPolicy,
        names: [ProjectSessionAudit.ApprovedName], source: SessionPopulationObservation.Capture,
        request: SessionPopulationObservation.Request) -> Value? {
        guard let task = capturedSend(policy: policy, names: names, source: source, request: request),
              task.desired != task.before,
              var before = assignmentValue(task.before).objectValue else { return nil }
        let checkedMode = source.freshPopulation?.checkedOutputs.contains {
            $0.source.matches(task.pair.strip) && $0.sendOrdinal == task.ordinal
        } == true
        if checkedMode { before["mode"] = .string("post_fader") }
        else { before["required_mode_at_apply"] = .string("post_fader") }
        if let level = task.footprint.first(where: { $0.ordinal == task.ordinal })?.levelDB {
            before["level_db"] = .string(level)
        }
        before["level_raw"] = .int(0)
        before["bypassed"] = .bool(false)
        let dependencies: [Value]
        if policy.outputs.isEmpty || !policy.receivers.isEmpty {
            dependencies = names.isEmpty ? [] : [.string("name_" + task.handle)]
        } else {
            dependencies = [.string("output_" + task.handle)]
        }
        return .object(["id": .string("send_" + task.handle),
            "kind": .string(task.desired == nil ? "local_send_removal" : "local_send_output"),
            "target_ref": .string(task.reference.rawValue), "mixer_ref": .string(task.mixerRef.rawValue),
            "observed_ordinal": .int(task.ordinal),
            "before": .object(before),
            "after": task.desired.map(assignmentValue) ?? .object(["kind": .string("no_send")]),
            "dependencies": .array(dependencies), "blocked_reasons": .array([]),
            "required_invariants": .array(["captured_track_strip_pair", "original_send_control",
                "checked_send_readback", "conditional_owned_send_inverse"].map(Value.string))])
    }

    static func creationInventory(policy: ProjectSessionAudit.IntentPolicy, names: [ProjectSessionAudit.ApprovedName],
                                  source: SessionPopulationObservation.Capture,
                                  request: SessionPopulationObservation.Request) -> [Value] {
        guard !policy.receivers.isEmpty else { return [] }
        return capturedOutput(policy: policy, names: names, source: source, request: request)?.inventory ?? []
    }

    static func capturedOutputStep(policy: ProjectSessionAudit.IntentPolicy, names: [ProjectSessionAudit.ApprovedName],
                                   source: SessionPopulationObservation.Capture,
                                   request: SessionPopulationObservation.Request) -> Value? {
        guard let task = capturedOutput(policy: policy, names: names, source: source, request: request) else { return nil }
        let nameChanged = names.first.map { name in
            source.tracks.first(where: { $0.physicalBinding?.matches(task.pair.track) == true })?.name
                .utf8.elementsEqual(name.name.utf8) == false
        } ?? false
        if let bus = task.creationBus {
            return .object(["id": .string("output_" + task.handle), "kind": .string("create_aux_by_output"),
                "target_ref": .string(task.reference.rawValue), "mixer_ref": .string(task.mixerRef.rawValue),
                "before": assignmentValue(task.before), "after": assignmentValue(task.desired),
                "input_bus": .int(bus), "initial_settings": .string("observed_host_defaults"),
                "dependencies": .array(!policy.sends.isEmpty ? [.string("send_" + task.handle)]
                    : nameChanged ? [.string("name_" + task.handle)] : []), "blocked_reasons": .array([]),
                "required_invariants": .array(["free_bus_at_execution", "one_new_receiver", "unchanged_headers",
                    "preserved_peers", "conditional_unlink_and_delete"].map(Value.string))])
        }
        return .object(["id": .string("output_" + task.handle), "kind": .string("local_output"),
            "target_ref": .string(task.reference.rawValue), "mixer_ref": .string(task.mixerRef.rawValue),
            "before": assignmentValue(task.before), "after": assignmentValue(task.desired),
            "dependencies": .array(nameChanged ? [.string("name_" + task.handle)] : []), "blocked_reasons": .array([]),
            "required_invariants": .array(["captured_track_strip_pair", "local_strip_footprint",
                "checked_output_readback", "conditional_original_header_inverse"].map(Value.string))])
    }

    /// The existing adapter's finite scope and captured footprint, shared with planning.
    /// This reads no host state. Availability at this instant is not execution authority:
    /// retained application still revalidates the registry and independently reads AX.
    static func canVerifyCapturedGoals(policy: ProjectSessionAudit.IntentPolicy, policyValue: Value,
                                      names: [ProjectSessionAudit.ApprovedName],
                                      source: SessionPopulationObservation.Capture,
                                      request: SessionPopulationObservation.Request) -> Bool {
        FeatureFlags.adr002TargetRef && capturedGoals(policy: policy, policyValue: policyValue,
            names: names, source: source, request: request) != nil
    }

    private static func capturedGoals(policy originalPolicy: ProjectSessionAudit.IntentPolicy, policyValue: Value,
                                      names: [ProjectSessionAudit.ApprovedName],
                                      source: SessionPopulationObservation.Capture,
                                      request: SessionPopulationObservation.Request) -> CapturedGoals? {
        let input = capturedInput(policy: originalPolicy, names: names, source: source, request: request)
        guard originalPolicy.inputs.isEmpty || input != nil else { return nil }
        if let input, !originalPolicy.outputs.isEmpty {
            guard names.isEmpty,
                  let output = capturedOutput(policy: originalPolicy, names: names, source: source, request: request),
                  input.before == input.desired,
                  output.reference == input.reference, output.mixerRef == input.mixerRef,
                  output.pair.track.matches(input.pair.track), output.pair.strip.matches(input.pair.strip),
                  case .issued(let project)? = source.projectIssuance else { return nil }
            return .init(projectRef: project, document: input.pair.track.document, mixer: nil,
                names: [], renameCapture: nil, output: output, input: input)
        }
        if let input, names.isEmpty {
            guard case .issued(let project)? = source.projectIssuance else { return nil }
            return .init(projectRef: project, document: input.pair.track.document, mixer: nil,
                names: [], renameCapture: nil, input: input)
        }
        let naming = ProjectSessionAudit.normalizedMixerNaming(policy: originalPolicy, names: names,
            capture: source, request: request)
        guard naming.reasons.isEmpty else { return nil }
        let policy = naming.policy
        let send = capturedSend(policy: policy, names: names, source: source, request: request)
        let output = capturedOutput(policy: policy, names: names, source: source, request: request)
        if let output, let send, names.isEmpty,
           !policy.outputs.isEmpty, !policy.sends.isEmpty,
           output.reference == send.reference, output.mixerRef == send.mixerRef,
           output.pair.track.matches(send.pair.track), output.pair.strip.matches(send.pair.strip),
           output.before != output.desired, send.before != send.desired,
           case .issued(let project)? = source.projectIssuance {
            return .init(projectRef: project, document: output.pair.track.document, mixer: nil,
                names: [], renameCapture: nil, output: output, send: send)
        }
        if let send, names.isEmpty, policy.outputs.isEmpty,
           case .issued(let project)? = source.projectIssuance {
            return .init(projectRef: project, document: send.pair.track.document, mixer: nil,
                names: [], renameCapture: nil, send: send)
        }
        if names.isEmpty, let receivers = capturedReceiverKeeps(policy: policy, source: source, request: request),
           case .issued(let project)? = source.projectIssuance, let document = receivers.first?.input.owner.document {
            return .init(projectRef: project, document: document, mixer: nil, names: [], renameCapture: nil,
                receivers: receivers)
        }
        if let output, names.isEmpty, policy.sends.isEmpty,
           case .issued(let project)? = source.projectIssuance {
            return .init(projectRef: project, document: output.pair.track.document, mixer: nil,
                names: [], renameCapture: nil, output: output)
        }
        if let sort = capturedSort(policy: policy, names: names, source: source, request: request),
           case .issued(let project)? = source.projectIssuance {
            var mixer: MixerTask?
            if let desired = policy.mixerVisible {
                guard let before = source.freshPopulation?.presentationObservation?.mixerVisible,
                      sort.binding.navigationBaseline != nil, sort.binding.focus != nil,
                      before == desired || sort.binding.finalVisibilityFocusQualified,
                      !(before && !desired && sort.binding.mixerFocusWouldBeRetired && sort.binding.survivingFocus == nil) else { return nil }
                mixer = .init(before: before, desired: desired, binding: sort.binding)
            }
            return .init(projectRef: project, document: sort.binding.document, mixer: mixer,
                names: [], renameCapture: nil, sort: sort)
        }
        guard policy.trackSort == nil, policy.roles.isEmpty, (policy.outputs.isEmpty || output != nil),
              (policy.sends.isEmpty || send != nil), policy.receivers.isEmpty || output?.creationBus != nil,
              policy.protectedPaths.isEmpty,
              names.count == policy.targets.count,
              !names.isEmpty || policy.mixerVisible != nil,
              case .issued(let issued)? = source.projectIssuance, policy.projectRef == issued else { return nil }
        var goals: [NameGoal] = []
        if !names.isEmpty {
            guard request.domains.contains(.tracks), source.referencesEnabled,
                  SessionPopulationObservation.trackRowReadbackReasons(capture: source).isEmpty,
                  let references = source.issued, let projectPath = source.project.filePath,
                  source.freshPopulation?.stable == true else { return nil }
            for name in names {
                guard let target = policy.targets.first(where: { $0.handle == name.target }),
                      case .located(let index) = ProjectSessionAudit.locate(target.trackRef, in: references) else { return nil }
                let rows = source.tracks.filter { $0.id == index }
                guard rows.count == 1, let row = rows.first,
                      let binding = row.physicalBinding,
                      binding.exposure?.hasEnded != true,
                      binding.projectPath?.utf8.elementsEqual(projectPath.utf8) == true,
                      goals.allSatisfy({ !CFEqual($0.binding.header, binding.header) }) else { return nil }
                goals.append(.init(reference: target.trackRef, mixerRef: target.mixerRef,
                    before: row.name, name: name.name, binding: binding))
            }
            guard let document = goals.first?.binding.document,
                  goals.allSatisfy({ $0.binding.document.utf8.elementsEqual(document.utf8)
                      && CFEqual($0.binding.window, goals[0].binding.window) }) else { return nil }
        }
        let changed = goals.filter { !$0.before.utf8.elementsEqual($0.name.utf8) }
        guard changed.count <= ProjectSessionAudit.maximumApprovedNames else { return nil }
        // Where the selection is, so that the writer can select its track and come back. Without it the writer
        // selects nothing, and a plan of one name on any other track was refused (12-31: 0 of 6 on 13.0.1).
        var selectionOrigin: AXTrackBinding.Binding?
        if source.tracks.allSatisfy({ $0.selectionReadback != nil }),
           source.tracks.filter({ $0.selectionReadback == true }).count == 1,
           source.channelStrips.allSatisfy({ $0.name != nil }) {
            selectionOrigin = source.tracks.first(where: { $0.selectionReadback == true })?.physicalBinding
        }
        // Display-name collisions do not retarget these exact physical pairs.
        // Earlier peer changes still require the adapter's own per-target receipts.
        if changed.count > 1 { guard selectionOrigin != nil else { return nil } }
        // One name needs it only when its track is not the selected one. Beside a route change that task holds the
        // strip and the selection itself.
        if let only = changed.first, changed.count == 1,
           output != nil || send != nil || input != nil || selectionOrigin.map({ only.binding.matches($0) }) == true {
            selectionOrigin = nil
        }
        if changed.isEmpty { selectionOrigin = nil }
        for goal in changed {
            guard FeatureFlags.adr004MutationSaga, policy.mixerVisible == nil,
                  request.domains.contains(.strips) || (request.nameAssociationsOnly && source.freshPopulation?.savedArrangeTypes != nil),
                  request.domains.contains(.associations),
                  ExactTrackNameAdapter.hasCapturedCoupledFootprint(.init(projectReference: issued,
                    targetReference: goal.reference, expectedBefore: goal.before, desiredAfter: goal.name),
                    capture: source) else { return nil }
        }
        guard let desired = policy.mixerVisible else {
            guard policyValue.objectValue?["presentation"] == nil,
                  let document = goals.first?.binding.document else { return nil }
            return .init(projectRef: issued, document: document, mixer: nil, names: goals,
                renameCapture: changed.isEmpty && !goals.contains(where: { $0.mixerRef != nil }) ? nil : source,
                selectionOrigin: selectionOrigin, output: output, send: send, input: input)
        }
        guard policyValue.objectValue?["presentation"]?.objectValue.map({ Set($0.keys) == ["mixer_visible"] }) == true,
              let fresh = source.freshPopulation, fresh.stable,
              let before = fresh.presentationObservation?.mixerVisible,
              fresh.presentationObservation?.isPlaying == false,
              fresh.presentationObservation?.isRecording == false,
              let binding = fresh.presentationBinding,
              binding.navigationBaseline != nil, binding.transport != nil,
              binding.pid != nil, binding.app != nil, binding.focus != nil,
              goals.allSatisfy({ CFEqual($0.binding.window, binding.window)
                  && $0.binding.document.utf8.elementsEqual(binding.document.utf8) }) else { return nil }
        if before, !desired, binding.mixerFocusWouldBeRetired, binding.survivingFocus == nil { return nil }
        if before != desired, !binding.finalVisibilityFocusQualified { return nil }
        return .init(projectRef: issued, document: binding.document,
            mixer: .init(before: before, desired: desired, binding: binding), names: goals, renameCapture: nil)
    }

    private static func capturedSort(policy: ProjectSessionAudit.IntentPolicy,
                                     names: [ProjectSessionAudit.ApprovedName],
                                     source: SessionPopulationObservation.Capture,
                                     request: SessionPopulationObservation.Request) -> SortTask? {
        guard FeatureFlags.adr004MutationSaga, let sort = policy.trackSort,
              names.isEmpty, policy.targets.isEmpty, policy.roles.isEmpty, policy.outputs.isEmpty,
              policy.sends.isEmpty, policy.receivers.isEmpty, policy.protectedPaths.isEmpty,
              request.scope == .wholeProject, request.domains == [.tracks],
              source.before == source.after, source.referencesEnabled, !source.referencesStale,
              case .issued(let project)? = source.projectIssuance, policy.projectRef == project,
              let fresh = source.freshPopulation, fresh.stable, fresh.hiddenTracksShown == true,
              SessionPopulationObservation.build(request: request, capture: source).tracks.coverage == .complete,
              !source.tracks.isEmpty, source.tracks.allSatisfy({ $0.isStackHeader == false && $0.physicalBinding != nil }),
              Set(source.tracks.map(\.name)).count == source.tracks.count,
              let issued = source.issued, let snapshot = source.targetSnapshot,
              let binding = fresh.presentationBinding, let transport = binding.transport,
              !transport.isPlaying, !transport.isRecording, binding.app != nil, binding.pid != nil,
              fresh.presentationObservation?.isPlaying == false, fresh.presentationObservation?.isRecording == false,
              fresh.presentationObservation?.uiLocale == binding.uiLocale,
              sort.criterion.measuredLabel(for: binding.uiLocale) != nil,
              sort.inverseCriterion.measuredLabel(for: binding.uiLocale) != nil else { return nil }
        let before = issued.byRow.compactMap { $0?.rawValue }
        guard before.count == source.tracks.count, Set(before).count == before.count,
              sort.expectedOrder.count == before.count, Set(sort.expectedOrder) == Set(before),
              source.tracks.allSatisfy({ row in row.physicalBinding.map {
                  CFEqual($0.window, binding.window) && $0.document.utf8.elementsEqual(binding.document.utf8)
                      && $0.exposure?.hasEnded != true
              } == true }) else { return nil }
        return .init(policy: sort, before: before, rows: source.tracks, binding: binding, snapshot: snapshot)
    }
    let plan: SagaPlan
    let projectRef: TargetReference
    private let mixerTask: MixerTask?
    private let nameGoals: [NameGoal]
    private let renameCapture: SessionPopulationObservation.Capture?
    private var selectionOrigin: AXTrackBinding.Binding?
    private var sortTask: SortTask?
    private var renewedHeaders: [String: AXUIElement] = [:]
    private var saves = 0
    private var unverifiedStrips: [String] = []
    private var unverifiedMixer: [String] = []

    func recordUnverifiedMixer(_ routes: [AuxBus.Strip]) {
        let names = AuxBus.unverified(routes)
        AuxBus.includeUnverified(names, in: &unverifiedMixer)
    }
    private var leftoverStrips: [String] = []
    private var movedOrder: [String]?
    private var sortedOrder: [String]? { sortInverseConsumed ? sortTask?.before : (movedOrder ?? sortTask?.policy.expectedOrder) }
    private let outputTask: OutputTask?
    private let sendTask: SendTask?
    private let inputTask: InputTask?
    private var outputPair: AccessibilityChannel.HeldSelectionAssociation.Pair?
    private var outputRenewal: AccessibilityChannel.OriginalHeaderSourceRenewal?
    private var outputProof: AccessibilityChannel.HeldSelectionAssociation? {
        // The inspected names let the proof outlive a redraw of the Mixer.
        didSet {
            guard let outputProof else { return }
            if let oldValue, oldValue !== outputProof { outputProof.retainCensusLabels(from: oldValue) }
            if let rows = nameFootprintTask?.capture.channelStrips { outputProof.retainCensusLabels(rows) }
        }
    }
    private var outputOriginalMixerGeometry: AccessibilityChannel.HeldSelectionAssociation.MixerViewportGeometry?
    private var outputGeometrySampled = false
    private var outputAttempted = false
    private var outputApplied = false
    private var outputInverseConsumed = false
    private var outputPeerReadbackUnavailable = false
    private var peersUndrawn = false

    /// The source's own Output menu names the strip that reads each bus. That is the input
    /// assignment as Logic knows it, whatever the slots show, and no receiver's menu has to be
    /// opened for it: every one of those makes Logic draw 28 of 37 strips again (13.0.1, 12-28).
    /// It decides only when every bus has exactly one reader, the strip captured at that place
    /// with that input, and the source reads no bus. Names that repeat decide nothing.
    static func menuProvesInputs(_ buses: [Int], readers: [Int: String], source: Int,
                                 names: [String], capturedInputs: [String?], liveInputs: [Int: String]) -> Bool {
        guard names.count == capturedInputs.count, names.indices.contains(source), !names[source].isEmpty,
              names.filter({ $0.utf8.elementsEqual(names[source].utf8) }).count == 1,
              !readers.values.contains(where: { $0.utf8.elementsEqual(names[source].utf8) }) else { return false }
        return buses.allSatisfy { bus in
            guard let reader = readers[bus] else { return false }
            let named = names.indices.filter { names[$0].utf8.elementsEqual(reader.utf8) }
            let shown = capturedInputs.indices.filter { capturedInputs[$0].flatMap(AuxBus.number) == bus }
            guard named.count == 1, shown == named, let row = named.first, row != source,
                  let captured = capturedInputs[row], let live = liveInputs[row] else { return false }
            return live.utf8.elementsEqual(captured.utf8)
        }
    }

    /// The same proof on the live strips, for a capture that opened no menu itself. A capture with
    /// checkmarks keeps its own way, and so does everything this does not decide.
    private func outputMenuProvesInputs(_ buses: [Int], capture: SessionPopulationObservation.Capture,
        captured pair: AccessibilityChannel.HeldSelectionAssociation.Pair,
        at current: AccessibilityChannel.HeldSelectionAssociation.Pair,
        reading: AccessibilityChannel.CheckedOutputReading) -> Bool {
        let runtime = current.track.runtime
        guard reading.assignment != nil, let readers = reading.busReaders,
              let source = capture.channelStrips.firstIndex(where: { $0.physicalBinding?.matches(pair.strip) == true }),
              let census = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: current.strip.mixer, runtime: runtime.ax)?.strips,
              census.count == capture.channelStrips.count, CFEqual(census[source], current.strip.strip) else { return false }
        let names = AXMixerStripBinding.stripLabels(census, runtime: runtime.ax)
        guard names.count == census.count, names.indices.allSatisfy({ i in
            // Only the source can carry a name this plan has already written and proved.
            i == source || names[i].utf8.elementsEqual((capture.channelStrips[i].name ?? "").utf8)
        }) else { return false }
        let inputs = capture.channelStrips.map(\.inputObservation?.source)
        var live: [Int: String] = [:]
        for i in inputs.indices where inputs[i].flatMap(AuxBus.number).map(buses.contains) == true {
            guard case .source(let label) = AXLogicProElements.inputSlotRead(in: census[i], runtime: runtime.ax).reading
            else { return false }
            live[i] = label
        }
        let proved = Self.menuProvesInputs(buses, readers: readers, source: source, names: names,
            capturedInputs: inputs, liveInputs: live)
        Log.info("Output menu names the readers: buses=\(buses) proved=\(proved)", subsystem: "saga")
        return proved
    }

    // A passive capture can still need a checked source menu to identify Bus
    // readers. This selects prerequisite discovery only, never admission.
    private static func openedNoMenu(_ capture: SessionPopulationObservation.Capture) -> Bool {
        capture.freshPopulation.map { $0.checkedInputs.isEmpty && $0.checkedOutputs.isEmpty } == true
    }

    /// A peer that Logic drew again outside the view: its inserts have no name yet and its bypass
    /// cannot be trusted (LB-204). This asks for one visit of the Mixer's ends, after which every
    /// name, bypass and route has to read as captured; it accepts no unread value.
    static func isUndrawnPeer(captured: ChannelStripState, live: ChannelStripState) -> Bool {
        guard captured.pluginsFullyObserved == true, live.pluginsFullyObserved != true,
              captured.name == live.name, let old = captured.physicalBinding, let new = live.physicalBinding,
              CFEqual(old.window, new.window), CFEqual(old.mixer, new.mixer),
              old.document.utf8.elementsEqual(new.document.utf8) else { return false }
        return !CFEqual(old.strip, new.strip)
    }

    private var mixerScroll: SessionPopulationObservation.UIEffects?

    func recordMixerScroll(_ effects: SessionPopulationObservation.UIEffects?) {
        guard let effects, effects.restoration == "partially_restored" else { return }
        let before = mixerScroll?.mixerOriginBefore
        mixerScroll = effects
        mixerScroll?.mixerOriginBefore = before ?? effects.mixerOriginBefore
    }

    /// Re-expose the peers. The caller verifies the entire footprint again.
    private func exposeUnreadPeers(_ proof: AccessibilityChannel.HeldSelectionAssociation?,
        restoring geometry: AccessibilityChannel.HeldSelectionAssociation.MixerViewportGeometry?,
        reference: TargetReference, track: AXTrackBinding.Binding) async -> Bool {
        guard outputPeerReadbackUnavailable, changedNameGoals.isEmpty || peersUndrawn,
              let proof, let geometry else { return false }
        let recovered = await proof.recoverMixerReadability(restoring: geometry, drawingAll: peersUndrawn, allowHorizontalMove: true,
            referenceIsCurrent: { [self] in
                guard await projectIsCurrent(allowPendingCancellation: true),
                      let target = await registry.resolve(reference), target.kind == .track,
                      target.physicalTrack?.matches(track) == true else { return false }
                return true
            }, stoppingWhen: {
                (try? SessionPopulationObservation.requireOwnedAcquisition()) == nil
            })
        recordMixerScroll(proof.effects)
        return recovered
    }
    private var outputEffect: AccessibilityChannel.ChangedOutputObservation?
    private var outputRestoredEffect: AccessibilityChannel.ChangedOutputObservation?
    private struct CheckedOutputEffect: @unchecked Sendable {
        let effect: AccessibilityChannel.ChangedOutputObservation
        let assignment: OutputAssignment
        let sampledAt: String
    }
    private struct CheckedOutputPrerequisiteReceipt: @unchecked Sendable {
        let retained: CheckedOutputEffect
        let pair: AccessibilityChannel.HeldSelectionAssociation.Pair
        let renewal: AccessibilityChannel.OriginalHeaderSourceRenewal
        let proof: AccessibilityChannel.HeldSelectionAssociation
    }
    private var checkedOutputEffect: CheckedOutputEffect?
    private var checkedRestoredOutputEffect: CheckedOutputEffect?
    private var checkedOutputPrerequisites: CheckedOutputPrerequisiteReceipt?
    private var outputRefreshPerformed = false
    private var sendInputPeerHeaders: [AXTrackBinding.Binding]?
    private var sendInputPeerHeadersPrepared = false
    private var combinedSendControl: AXLogicProElements.AssignedSendMenuControl?
    private var combinedOutputWriterPair: AccessibilityChannel.HeldSelectionAssociation.Pair?
    private var sortSnapshot: TargetRegistrySnapshot?
    private var sortProject: TargetReference?
    private var sortApplied = false
    private var sortInverseConsumed = false
    private var sortAttempted = false
    private var sortLeafOrder: [String]?
    /// The whole track list as this repair captured it and has just found it again, while its own sort runs.
    private(set) var sortLeafHeaders: [AXUIElement]?
    private struct NameExecution {
        var ran = false
        var capturedRead: ExactTrackNameAdapter.CapturedCoupledRead?
        var inverse: ExactTrackNameAdapter.OwnedInverse?
        var restored: ExactTrackNameAdapter.OwnedInverse?
        var restoredInputControl: AXMixerInputSlotBinding?
    }
    private struct ColorGoal: Sendable {
        let track: AXTrackBinding.Binding
        let index: Int
        let name: String
        let reading: SavedTrackColor.Reading
        let before: Int
        let after: Int

        func observed(_ saved: SavedTrackColor.Snapshot) -> ObservedState? {
            let actual = saved.reading(index)
            guard actual.known, actual.object_uuid == reading.object_uuid, actual.row_uuid == reading.row_uuid,
                  actual.strip == reading.strip, let value = actual.palette_index else { return nil }
            let read = SagaReadEvidence(readSource: .savedTrackColor, provenance: .liveIndependent,
                trackIndex: index, field: "color", observed: .int(value),
                sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
            return .init(value: .int(value), evidence: read.summary, read: read)
        }
    }
    // The saga compares exact scalars. Keep every ref and palette value in that scalar.
    private static func colorValue(_ values: [TargetReference: Int]) -> Value {
        let fields = values.map { [$0.key.rawValue, String($0.value)] }.sorted { $0[0] < $1[0] }
        return .string((try? JSONEncoder().encode(fields)).map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    private var changedColors: [TargetReference: ColorGoal] { colorGoals.filter { $0.value.before != $0.value.after } }

    private func colorSample(_ samples: [TargetReference: ObservedState]) -> ObservedState? {
        var values: [TargetReference: Int] = [:]
        for ref in changedColors.keys {
            guard let color = samples[ref]?.value.intValue else { return nil }
            values[ref] = color
        }
        guard !values.isEmpty else { return nil }
        return .init(read: .init(readSource: .savedTrackColor, provenance: .liveIndependent, trackIndex: nil,
            projectReference: projectRef.rawValue, field: "color", observed: Self.colorValue(values),
            sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date())))
    }

    private let colorGoals: [TargetReference: ColorGoal]
    private let layoutRowIDs: [String: String]
    private var selectionMoved = false
    private var writtenColors = Set<TargetReference>()
    private var savedDigest: String?
    private var orderedBatch: ExactTrackNameAdapter.OrderedBatch?
    private(set) var orderedAvailability: [SagaBeforeStateAvailability]?
    private var nameExecutions: [TargetReference: NameExecution] = [:]
    private let document: String
    private let cache: StateCache
    private let registry: TargetRegistry
    private let journal: SagaJournal
    // Cache observations and issued references have independently owned epochs.
    private let cacheProjectEpoch: UInt64
    private let registryProjectEpoch: UInt64
    private let receiverKeeps: [ReceiverKeep]
    private var ran = false
    private var transferredFocus: AXUIElement?
    private var ownedVisibility: Bool?
    private var ownedMixer: AXUIElement?

    private init(plan: SagaPlan, projectRef: TargetReference, document: String,
                 mixerTask: MixerTask? = nil, nameGoals: [NameGoal] = [],
                 renameCapture: SessionPopulationObservation.Capture? = nil,
                 selectionOrigin: AXTrackBinding.Binding? = nil, colorGoals: [TargetReference: ColorGoal] = [:], layoutRowIDs: [String: String] = [:], cacheProjectEpoch: UInt64,
                 sortTask: SortTask? = nil,
                 outputTask: OutputTask? = nil,
                 sendTask: SendTask? = nil,
                 inputTask: InputTask? = nil,
                 receiverKeeps: [ReceiverKeep] = [],
                 registryProjectEpoch: UInt64,
                 cache: StateCache, registry: TargetRegistry, journal: SagaJournal) {
        self.plan = plan; self.projectRef = projectRef; self.document = document
        self.mixerTask = mixerTask; self.nameGoals = nameGoals
        self.renameCapture = renameCapture
        self.selectionOrigin = selectionOrigin
        self.colorGoals = colorGoals
        self.layoutRowIDs = layoutRowIDs
        self.savedDigest = renameCapture?.freshPopulation?.savedArrangeDigest
        self.sortTask = sortTask
        self.outputTask = outputTask
        self.sendTask = sendTask
        self.inputTask = inputTask
        self.receiverKeeps = receiverKeeps
        self.cacheProjectEpoch = cacheProjectEpoch; self.registryProjectEpoch = registryProjectEpoch
        self.cache = cache; self.registry = registry; self.journal = journal
    }

    static func retained(id: String, digest: String, key: String, cache: StateCache,
                         registry: TargetRegistry, journal: SagaJournal) async -> ApprovedSessionRepair? {
        guard FeatureFlags.adr002TargetRef,
              let (canonical, source) = await cache.retainedRepairSource(id: id, digest: digest),
              SessionPopulationObservation.captureMovementReason(capture: source.capture) == nil,
              let targetSnapshot = source.capture.targetSnapshot,
              let data = canonical.json.data(using: .utf8),
              var object = try? JSONDecoder().decode(Value.self, from: data).objectValue,
              object["executable"]?.boolValue == true,
              object["plan_id"]?.stringValue == id, object["digest"]?.stringValue == digest,
              let preview = object["steps"]?.arrayValue,
              object["preview"]?.arrayValue == preview else { return nil }
        let writes = preview.prefix { $0.objectValue?["kind"] == .string("color") }
        let changes = writes.flatMap { $0.objectValue?["colors"]?.arrayValue ?? [$0] }
        let colors = changes + (object["color_keeps"]?.arrayValue ?? [])
        let layoutRowIDs = object["layout_row_ids"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
        guard (colors.isEmpty && layoutRowIDs.isEmpty) == !id.hasPrefix("plan_save_") else { return nil }
        let remainder = preview.dropFirst(writes.count)
        let steps = Array(remainder.prefix { $0.objectValue?["id"]?.stringValue?.hasPrefix("organize_") != true })
        let layout = remainder.dropFirst(steps.count)
        let organizing = !layout.isEmpty || !colors.isEmpty
        object.removeValue(forKey: "plan_id"); object.removeValue(forKey: "digest")
        guard let encoded = try? encodeJSONStrict(Value.object(object), compact: true),
              SHA256.hash(data: Data(encoded.utf8)).map({ String(format: "%02x", $0) }).joined() == digest else { return nil }
        guard let policyObject = object["approved_policy"]?.objectValue,
              case .accepted(let originalPolicy) = ProjectSessionAudit.parseIntentPolicy(policyObject),
              let names = ProjectSessionAudit.parseApprovedNames(object["approved_names"], policy: originalPolicy),
              ["reasons", "questions", "receiver_questions", "findings"].allSatisfy({
                  object[$0]?.arrayValue?.isEmpty == true
              }),
              let unchanged = object["unchanged_tasks"]?.arrayValue,
              let captured = capturedGoals(policy: originalPolicy, policyValue: .object(policyObject), names: names,
                  source: source.capture, request: source.request),
              object["new_object_inventory"]?.arrayValue == (captured.output?.inventory ?? layout.compactMap { $0.objectValue?["new_aux"] }),
              captured.output?.creationBus == nil || captured.send == nil
                  || object["planning_options"]?.objectValue?["allow_replace_send"] == .bool(true),
              captured.output?.creationBus == nil || object["planning_options"]?.objectValue?["allow_create_aux"] == .bool(true)
        else { return nil }
        let policy = ProjectSessionAudit.normalizedMixerNaming(policy: originalPolicy, names: names,
            capture: source.capture, request: source.request).policy
        let unchangedNames = names.filter { name in
            captured.names.contains { goal in
                policy.targets.first(where: { $0.handle == name.target })?.trackRef == goal.reference
                    && goal.before.utf8.elementsEqual(goal.name.utf8)
            }
        }
        var unchangedIDs = unchangedNames.map { "name_" + $0.target }
            + Set(captured.receivers.map(\.bus)).sorted().map { "receiver_keep_bus_\($0)" }
        if let send = captured.send, send.desired == send.before { unchangedIDs.append(send.goalID) }
        if let input = captured.input, input.desired == input.before { unchangedIDs.append("input_" + input.handle) }
        if let sort = captured.sort, sort.before == sort.policy.expectedOrder { unchangedIDs.append("track_sort") }
        guard unchanged.count == unchangedIDs.count,
              Set(unchanged.compactMap(\.stringValue)) == Set(unchangedIDs) else { return nil }
        let issued = captured.projectRef
        let goals = captured.names
        // Ordinary polls advance content revisions even for identical values.
        // This finite native adapter does not execute those cached rows: its
        // original physical goals are independently re-read before any effect.
        // Keep project/occlusion history strict; do not relax draft freshness.
        let boundary = await cache.captureBoundary(watching: SessionPopulationObservation.watchedSections)
        guard boundary.hasDocument, !boundary.axOccluded,
              boundary.occlusionRevision == source.capture.after.occlusionRevision,
              boundary.versions.values.allSatisfy({ $0.projectEpoch == source.capture.projectEpoch }),
              let currentProject = await registry.resolveCurrentProject(issued),
              currentProject.projectEpoch == targetSnapshot.projectEpoch else { return nil }
        for goal in goals {
            guard let current = await registry.resolve(goal.reference), current.kind == .track,
                  current.physicalTrack?.matches(goal.binding) == true else { return nil }
        }
        let changed = goals.filter { !$0.before.utf8.elementsEqual($0.name.utf8) }
        if let input = captured.input, changed.isEmpty, captured.output == nil {
            guard let current = await registry.resolve(input.reference), current.kind == .track,
                  current.physicalTrack?.matches(input.pair.track) == true,
                  let mixer = await registry.resolve(input.mixerRef), mixer.kind == .mixerStrip,
                  mixer.physicalMixerStrip?.matches(input.pair.strip) == true else { return nil }
            if input.before == input.desired {
                guard steps.isEmpty else { return nil }
                return .init(plan: .init(steps: [], idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest),
                    projectRef: issued, document: captured.document, nameGoals: goals,
                    cacheProjectEpoch: source.capture.projectEpoch, inputTask: input,
                    registryProjectEpoch: targetSnapshot.projectEpoch, cache: cache, registry: registry, journal: journal)
            }
            guard steps == [capturedInputStep(policy: policy, names: names, source: source.capture, request: source.request)] else { return nil }
            let saga = SagaPlan(steps: [inputSagaStep(input, project: issued)],
                idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest)
            return .init(plan: saga, projectRef: issued, document: captured.document, nameGoals: goals,
                cacheProjectEpoch: source.capture.projectEpoch, inputTask: input,
                registryProjectEpoch: targetSnapshot.projectEpoch, cache: cache, registry: registry, journal: journal)
        }
        if let output = captured.output, let send = captured.send, changed.isEmpty {
            guard output.reference == send.reference, output.mixerRef == send.mixerRef,
                  output.pair.track.matches(send.pair.track), output.pair.strip.matches(send.pair.strip),
                  output.before != output.desired, send.before != send.desired,
                  let outputStep = capturedOutputStep(policy: policy, names: names,
                    source: source.capture, request: source.request),
                  let sendStep = capturedSendStep(policy: policy, names: names,
                    source: source.capture, request: source.request),
                  steps == [outputStep, sendStep],
                  let current = await registry.resolve(output.reference), current.kind == .track,
                  current.physicalTrack?.matches(output.pair.track) == true,
                  let mixer = await registry.resolve(output.mixerRef), mixer.kind == .mixerStrip,
                  mixer.physicalMixerStrip?.matches(output.pair.strip) == true else { return nil }
            let saga = SagaPlan(steps: [
                .init(operationID: .mixerSetOutputVerified, targetRef: output.reference,
                    params: ["destination": .string(output.desired.token)],
                    expectedInverse: .init(operationID: .mixerSetOutputVerified,
                        valueParameter: "destination")),
                .init(operationID: .mixerSetSendOutputVerified, targetRef: send.mixerRef,
                    params: ["ordinal": .int(send.ordinal),
                        "destination": send.desired.map(assignmentValue) ?? .object(["kind": .string("no_send")]),
                        "expected_current": assignmentValue(send.before), "replace_existing": .bool(true),
                        "project_ref": .string(issued.rawValue)],
                    expectedInverse: .init(operationID: .mixerSetSendOutputVerified,
                        valueParameter: "destination"))
            ], idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest)
            return .init(plan: saga, projectRef: issued, document: captured.document,
                cacheProjectEpoch: source.capture.projectEpoch, outputTask: output, sendTask: send,
                registryProjectEpoch: targetSnapshot.projectEpoch,
                cache: cache, registry: registry, journal: journal)
        }
        if let send = captured.send, changed.isEmpty {
            guard let current = await registry.resolve(send.reference), current.kind == .track,
                  current.physicalTrack?.matches(send.pair.track) == true,
                  let mixer = await registry.resolve(send.mixerRef), mixer.kind == .mixerStrip,
                  mixer.physicalMixerStrip?.matches(send.pair.strip) == true else { return nil }
            if send.desired == send.before {
                guard steps.isEmpty else { return nil }
                return .init(plan: .init(steps: [], idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest),
                    projectRef: issued, document: captured.document,
                    cacheProjectEpoch: source.capture.projectEpoch, sendTask: send,
                    registryProjectEpoch: targetSnapshot.projectEpoch, cache: cache, registry: registry, journal: journal)
            }
            guard steps == [capturedSendStep(policy: policy, names: names, source: source.capture, request: source.request)] else { return nil }
            let saga = SagaPlan(steps: [.init(operationID: .mixerSetSendOutputVerified, targetRef: send.mixerRef,
                params: ["ordinal": .int(send.ordinal),
                    "destination": send.desired.map(assignmentValue) ?? .object(["kind": .string("no_send")]),
                    "expected_current": assignmentValue(send.before), "replace_existing": .bool(true),
                    "project_ref": .string(issued.rawValue)],
                expectedInverse: .init(operationID: .mixerSetSendOutputVerified, valueParameter: "destination"))],
                idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest)
            return .init(plan: saga, projectRef: issued, document: captured.document,
                cacheProjectEpoch: source.capture.projectEpoch, sendTask: send,
                registryProjectEpoch: targetSnapshot.projectEpoch, cache: cache, registry: registry, journal: journal)
        }
        if let output = captured.output, changed.isEmpty {
            guard steps == [capturedOutputStep(policy: policy, names: names, source: source.capture, request: source.request)],
                  let current = await registry.resolve(output.reference), current.kind == .track,
                  current.physicalTrack?.matches(output.pair.track) == true,
                  let mixer = await registry.resolve(output.mixerRef), mixer.kind == .mixerStrip,
                  mixer.physicalMixerStrip?.matches(output.pair.strip) == true else { return nil }
            let saga = SagaPlan(steps: [.init(operationID: .mixerSetOutputVerified, targetRef: output.reference,
                params: ["destination": .string(output.desired.token)],
                expectedInverse: .init(operationID: .mixerSetOutputVerified, valueParameter: "destination"))],
                idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest)
            return .init(plan: saga, projectRef: issued, document: captured.document, nameGoals: goals,
                cacheProjectEpoch: source.capture.projectEpoch, outputTask: output, inputTask: captured.input,
                registryProjectEpoch: targetSnapshot.projectEpoch,
                cache: cache, registry: registry, journal: journal)
        }
        if let sort = captured.sort {
            let matching = sort.before == sort.policy.expectedOrder
            guard steps.count == (matching ? 0 : 1) + (captured.mixer == nil ? 0 : 1) else { return nil }
            var sagaSteps: [SagaStep] = []
            if !matching {
                guard let step = steps[0].objectValue,
                      step["kind"] == .string("track_sort"), step["target_ref"] == .string(issued.rawValue),
                      step["before"]?.objectValue?["order"] == .array(sort.before.map(Value.string)),
                      step["after"]?.objectValue?["criterion"] == .string(sort.policy.criterion.rawValue),
                      step["after"]?.objectValue?["order"] == .array(sort.policy.expectedOrder.map(Value.string)),
                      step["inverse"]?.objectValue?["criterion"] == .string(sort.policy.inverseCriterion.rawValue),
                      step["inverse"]?.objectValue?["expected_order"] == .array(sort.before.map(Value.string)),
                      step["blocked_reasons"]?.arrayValue?.isEmpty == true,
                      step["dependencies"]?.arrayValue?.isEmpty == true,
                      let orderValue = sortOrderValue(sort.policy.expectedOrder) else { return nil }
                sagaSteps.append(.init(operationID: .tracksSortVerified, targetRef: issued,
                    params: ["criterion": .string(sort.policy.criterion.rawValue),
                             "expected_order": orderValue],
                    expectedInverse: .init(operationID: .tracksSortVerified, valueParameter: "expected_order")))
            }
            if let mixer = captured.mixer {
                guard let view = steps[matching ? 0 : 1].objectValue, view["kind"] == .string("mixer_visibility"),
                      view["target_ref"] == .string(issued.rawValue),
                      view["before"]?.objectValue?["visible"] == .bool(mixer.before),
                      view["after"]?.objectValue?["visible"] == .bool(mixer.desired),
                      view["dependencies"] == .array(matching ? [] : [.string("track_sort")]),
                      view["blocked_reasons"]?.arrayValue?.isEmpty == true else { return nil }
                sagaSteps.append(.init(operationID: .navigateToggleView, targetRef: issued,
                    params: ["view": .string("mixer"), "visible": .bool(mixer.desired)],
                    expectedInverse: .init(operationID: .navigateToggleView, valueParameter: "visible")))
            }
            let saga = SagaPlan(steps: sagaSteps,
                idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest)
            return .init(plan: saga, projectRef: issued, document: captured.document,
                mixerTask: captured.mixer, cacheProjectEpoch: source.capture.projectEpoch, sortTask: sort,
                registryProjectEpoch: targetSnapshot.projectEpoch, cache: cache, registry: registry, journal: journal)
        }
        if let renameCapture = captured.renameCapture ?? (organizing ? source.capture : nil), !changed.isEmpty || organizing {
            var origin = captured.selectionOrigin
            if organizing {
                guard renameCapture.tracks.allSatisfy({ $0.selectionReadback != nil }),
                      renameCapture.tracks.filter({ $0.selectionReadback == true }).count == 1 else { return nil }
                origin = renameCapture.tracks.first(where: { $0.selectionReadback == true })?.physicalBinding
            }
            let inputSteps = captured.input.map { $0.before == $0.desired ? 0 : 1 } ?? 0
            guard steps.count == changed.count + (captured.output == nil ? 0 : 1)
                + (captured.send == nil ? 0 : 1) + inputSteps else { return nil }
            for (value, goal) in zip(steps, changed) {
                guard let step = value.objectValue,
                      step["kind"] == .string("name"), step["target_ref"] == .string(goal.reference.rawValue),
                      step["before"]?.objectValue?["name"] == .string(goal.before),
                      step["after"]?.objectValue?["name"] == .string(goal.name),
                      step["blocked_reasons"]?.arrayValue?.isEmpty == true,
                      step["dependencies"]?.arrayValue?.isEmpty == true else { return nil }
                if let origin = policy.targets.first(where: { $0.trackRef == goal.reference })?.mixerRef {
                    guard step["requested_mixer_ref"] == .string(origin.rawValue),
                          step["coupled_after"] == .array([goal.reference, origin].map {
                              .object(["target_ref": .string($0.rawValue), "name": .string(goal.name)])
                          }) else { return nil }
                }
            }
            var sagaSteps: [SagaStep] = changed.map { goal in .init(operationID: .tracksRename, targetRef: goal.reference,
                params: ["name": .string(goal.name)],
                expectedInverse: .init(operationID: .tracksRename, valueParameter: "name")) }
            if let output = captured.output {
                guard steps.last == capturedOutputStep(policy: policy, names: names, source: source.capture, request: source.request),
                      let current = await registry.resolve(output.reference), current.kind == .track,
                      current.physicalTrack?.matches(output.pair.track) == true,
                      let mixer = await registry.resolve(output.mixerRef), mixer.kind == .mixerStrip,
                      mixer.physicalMixerStrip?.matches(output.pair.strip) == true else { return nil }
                sagaSteps.append(.init(operationID: .mixerSetOutputVerified, targetRef: output.reference,
                    params: ["destination": .string(output.desired.token)],
                    expectedInverse: .init(operationID: .mixerSetOutputVerified, valueParameter: "destination")))
            }
            if let send = captured.send {
                guard steps[changed.count] == capturedSendStep(policy: policy, names: names, source: source.capture, request: source.request),
                      let current = await registry.resolve(send.reference), current.kind == .track,
                      current.physicalTrack?.matches(send.pair.track) == true,
                      let mixer = await registry.resolve(send.mixerRef), mixer.kind == .mixerStrip,
                      mixer.physicalMixerStrip?.matches(send.pair.strip) == true,
                      let desired = send.desired else { return nil }
                sagaSteps.append(.init(operationID: .mixerSetSendOutputVerified, targetRef: send.mixerRef,
                    params: ["ordinal": .int(send.ordinal), "destination": assignmentValue(desired),
                        "expected_current": assignmentValue(send.before), "replace_existing": .bool(true),
                        "project_ref": .string(issued.rawValue)],
                    expectedInverse: .init(operationID: .mixerSetSendOutputVerified, valueParameter: "destination")))
            }
            if captured.output?.creationBus != nil, captured.send != nil {
                guard sagaSteps.count == 3, changed.count == 1 else { return nil }
                sagaSteps.swapAt(1, 2)
            }
            if let input = captured.input {
                guard let current = await registry.resolve(input.reference), current.kind == .track,
                      current.physicalTrack?.matches(input.pair.track) == true,
                      let mixer = await registry.resolve(input.mixerRef), mixer.kind == .mixerStrip,
                      mixer.physicalMixerStrip?.matches(input.pair.strip) == true else { return nil }
                if input.before != input.desired {
                    guard steps.last == capturedInputStep(policy: policy, names: names, source: source.capture, request: source.request) else { return nil }
                    sagaSteps.append(inputSagaStep(input, project: issued))
                }
            }
            var colorGoals: [TargetReference: ColorGoal] = [:]
            var colorSteps: [SagaStep] = []
            for value in colors {
                guard object["save"] == .bool(true), origin != nil,
                      let row = value.objectValue, let raw = row["target_ref"]?.stringValue,
                      let before = row["before"]?.objectValue?["color"]?.intValue,
                      let after = row["after"]?.objectValue?["color"]?.intValue,
                      let reading = await cache.savedColorBinding(raw, snapshotID: source.capture.captureID),
                      reading.palette_index == before,
                      let binding = await registry.resolve(TargetReference(rawValue: raw)),
                      let physical = binding.physicalTrack, colorGoals[binding.reference] == nil,
                      let index = renameCapture.tracks.firstIndex(where: { $0.physicalBinding?.matches(physical) == true })
                else { return nil }
                colorGoals[binding.reference] = ColorGoal(track: physical, index: index, name: binding.descriptor.trackName,
                    reading: reading, before: before, after: after)
            }
            let changedColors = colorGoals.filter { $0.value.before != $0.value.after }
            if let first = changedColors.min(by: { $0.value.index < $1.value.index }) {
                colorSteps.append(.init(operationID: .tracksSetColorVerified, targetRef: first.key,
                    params: ["color": Self.colorValue(changedColors.mapValues(\.after))],
                    expectedInverse: .init(operationID: .tracksSetColorVerified, valueParameter: "color")))
            }
            // Rebuilt headers alone cannot distinguish twins. Require a saved
            // row for each twin and consent to verify the resulting order.
            if !layout.isEmpty {
                let twins = Dictionary(grouping: renameCapture.tracks, by: \.name).values.filter { $0.count > 1 }
                for group in twins {
                    for row in group {
                        guard let ref = renameCapture.issued?.byTrackIndex[row.id],
                              object["save"] == .bool(true), layoutRowIDs[ref.rawValue] != nil else { return nil }
                    }
                }
            }
            for raw in layout {
                guard let row = raw.objectValue else { return nil }
                if row["kind"] == .string("move"), let tracks = row["tracks"], let anchor = tracks.arrayValue?.first?.stringValue,
                   let before = row["before"]?.arrayValue?.compactMap(\.stringValue),
                   let after = row["after"]?.arrayValue?.compactMap(\.stringValue),
                   let old = sortOrderValue(before), let new = sortOrderValue(after) {
                    sagaSteps.append(.init(operationID: .tracksStack, targetRef: TargetReference(rawValue: anchor),
                        params: ["via": .string("temporary_folder"), "tracks": tracks, "before": old, "after": new, "grouped": new],
                        expectedInverse: .init(operationID: .tracksStack, valueParameter: "grouped")))
                } else if row["kind"] == .string("sort"), row["inverse_criterion"] == .string("audio_channel"),
                   renameCapture.freshPopulation?.audioOrder == true,
                   let order = row["after"]?.arrayValue?.compactMap(\.stringValue),
                   let after = sortOrderValue(order) {
                    sagaSteps.append(.init(operationID: .tracksSortVerified, targetRef: issued,
                        params: ["criterion": .string("track_name"), "expected_order": after],
                        expectedInverse: .init(operationID: .tracksSortVerified, valueParameter: "expected_order")))
                } else {
                    guard let members = row["members"], let first = members.arrayValue?.first?.stringValue,
                          let kind = row["stack"] else { return nil }
                    var params: [String: Value] = ["members": members, "kind": kind, "grouped": .bool(true)]
                    params["name"] = row["name"]
                    sagaSteps.append(.init(operationID: .tracksStack, targetRef: TargetReference(rawValue: first),
                        params: params,
                        expectedInverse: .init(operationID: .tracksStack, valueParameter: "grouped")))
                }
            }
            let saga = SagaPlan(steps: colorSteps + sagaSteps,
                idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest,
                canonicalStepIDs: preview.compactMap { $0.objectValue?["id"]?.stringValue })
            return .init(plan: saga, projectRef: issued, document: captured.document, nameGoals: goals,
                renameCapture: renameCapture, selectionOrigin: origin, colorGoals: colorGoals, layoutRowIDs: layoutRowIDs,
                cacheProjectEpoch: source.capture.projectEpoch, outputTask: captured.output, sendTask: captured.send, inputTask: captured.input,
                registryProjectEpoch: targetSnapshot.projectEpoch, cache: cache, registry: registry, journal: journal)
        }
        if steps.isEmpty {
            guard captured.mixer == nil else { return nil }
            if !captured.receivers.isEmpty {
                guard let observed = capturedReceiverKeepObservations(policy: policy, source: source.capture, request: source.request),
                      object["existing_receiver_observations"] == .array(observed) else { return nil }
            }
            return .init(plan: .init(steps: [], idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest),
                projectRef: issued, document: captured.document, nameGoals: goals,
                renameCapture: captured.renameCapture,
                cacheProjectEpoch: source.capture.projectEpoch, receiverKeeps: captured.receivers,
                registryProjectEpoch: targetSnapshot.projectEpoch,
                cache: cache, registry: registry, journal: journal)
        }
        guard steps.count == 1,
              let step = steps[0].objectValue, step["kind"]?.stringValue == "mixer_visibility",
              step["blocked_reasons"]?.arrayValue?.isEmpty == true,
              let rawRef = step["target_ref"]?.stringValue,
              issued.rawValue == rawRef,
              let before = step["before"]?.objectValue?["visible"]?.boolValue,
              let desired = step["after"]?.objectValue?["visible"]?.boolValue,
              let mixer = captured.mixer, mixer.before == before, mixer.desired == desired
        else { return nil }
        let saga = SagaPlan(steps: [.init(operationID: .navigateToggleView, targetRef: issued,
            params: ["view": .string("mixer"), "visible": .bool(desired)],
            expectedInverse: .init(operationID: .navigateToggleView, valueParameter: "visible"))],
            idempotencyKey: key, canonicalPlanID: id, canonicalDigest: digest)
        return .init(plan: saga, projectRef: issued, document: captured.document,
            mixerTask: mixer, nameGoals: goals,
            cacheProjectEpoch: source.capture.projectEpoch, registryProjectEpoch: targetSnapshot.projectEpoch,
            cache: cache, registry: registry, journal: journal)
    }

    func supports(_ step: SagaStep) -> Bool {
        if isLayoutStep(step) {
            return plan.steps.contains { original in
                original.targetRef == step.targetRef && original.operationID == step.operationID
                    && original.expectedInverse == step.expectedInverse
                    && original.params.filter { $0.key != step.expectedInverse.valueParameter }
                        == step.params.filter { $0.key != step.expectedInverse.valueParameter }
            }
        }
        if step.operationID == .tracksSetColorVerified, let ref = step.targetRef, changedColors[ref] != nil {
            return step.expectedInverse.operationID == .tracksSetColorVerified && step.expectedInverse.valueParameter == "color"
                && Set(step.params.keys) == ["color"] && plan.steps.contains { $0.operationID == step.operationID && $0.targetRef == ref }
                && (step.params["color"] == Self.colorValue(changedColors.mapValues(\.before))
                    || step.params["color"] == Self.colorValue(changedColors.mapValues(\.after)))
        }
        if inputTask != nil, step.operationID == .mixerSetInputBusVerified { return plan.steps.contains(step) }
        if sendTask != nil, step.operationID == .mixerSetSendOutputVerified { return plan.steps.contains(step) }
        if let task = outputTask, step.operationID == .mixerSetOutputVerified {
            return step.operationID == .mixerSetOutputVerified && step.targetRef == task.reference
                && Set(step.params.keys) == ["destination"]
                && [task.before.token, task.desired.token].contains(step.params["destination"]?.stringValue ?? "")
                && step.expectedInverse.operationID == .mixerSetOutputVerified
                && step.expectedInverse.valueParameter == "destination"
        }
        if let sort = sortTask, step.operationID == .tracksSortVerified {
            return step.operationID == .tracksSortVerified && step.targetRef == projectRef
                && Set(step.params.keys) == ["criterion", "expected_order"]
                && step.params["criterion"] == .string(sort.policy.criterion.rawValue)
                && [Self.sortOrderValue(sort.before), Self.sortOrderValue(sort.policy.expectedOrder)].contains(step.params["expected_order"] ?? .null)
                && step.expectedInverse.operationID == .tracksSortVerified
                && step.expectedInverse.valueParameter == "expected_order"
        }
        if let goal = changedNameGoals.first(where: { $0.reference == step.targetRef }) {
            return step.operationID == .tracksRename && step.targetRef == goal.reference
                && Set(step.params.keys) == ["name"]
                && (step.params["name"] == .string(goal.name) || step.params["name"] == .string(goal.before))
                && step.expectedInverse.operationID == .tracksRename && step.expectedInverse.valueParameter == "name"
        }
        return mixerTask != nil && step.operationID == .navigateToggleView && step.targetRef == projectRef
            && Set(step.params.keys) == ["view", "visible"] && step.params["view"] == .string("mixer")
            && step.params["visible"]?.boolValue != nil
            && step.expectedInverse.operationID == .navigateToggleView && step.expectedInverse.valueParameter == "visible"
    }

    /// Only a successfully retained, digest-checked canonical approval can supply this native
    /// witness. The public Saga parser cannot construct an ApprovedSessionRepair.
    func inputCustody(for step: SagaStep) -> (AccessibilityChannel.HeldSelectionAssociation.Pair,
        AXMixerInputSlotBinding, SessionPopulationObservation.Capture)? {
        guard let task = inputTask, step.operationID == .mixerSetInputBusVerified,
              supports(step), plan.steps.last == step,
              plan.steps.count == 1 || (plan.steps.count == 2 && changedNameGoals.count == 1
                && plan.steps.first?.operationID == .tracksRename), plan.canonicalPlanID != nil,
              plan.canonicalDigest != nil else { return nil }
        return (task.pair, task.control, task.capture)
    }

    private static func inputSagaStep(_ task: InputTask, project: TargetReference) -> SagaStep {
        .init(operationID: .mixerSetInputBusVerified, targetRef: task.reference,
            params: ["destination": assignmentValue(.bus(task.desired)),
                "expected_current": assignmentValue(.bus(task.before)), "replace_existing": .bool(true),
                "project_ref": .string(project.rawValue)],
            expectedInverse: .init(operationID: .mixerSetInputBusVerified, valueParameter: "destination"))
    }

    func matchingInputReadCustody() -> (SagaStep, AccessibilityChannel.HeldSelectionAssociation.Pair,
        AXMixerInputSlotBinding, SessionPopulationObservation.Capture)? {
        guard hasMatchingInputGoal, let task = inputTask,
              plan.canonicalPlanID != nil, plan.canonicalDigest != nil else { return nil }
        let selector = SagaStep(operationID: .mixerSetInputBusVerified, targetRef: task.reference,
            params: ["destination": Self.assignmentValue(.bus(task.desired)),
                "expected_current": Self.assignmentValue(.bus(task.before)), "replace_existing": .bool(true),
                "project_ref": .string(projectRef.rawValue)],
            expectedInverse: .init(operationID: .mixerSetInputBusVerified, valueParameter: "destination"))
        return (selector, task.pair, task.control, task.capture)
    }

    /// The retained approval, not discovery or a caller token, owns this one
    /// output-only Stereo/No Output step and its already-verified inverse.
    /// The scalar still checks the live source and protected footprint at its leaf.
    func ownsCanonicalNoOutputChange(before: OutputAssignment, destination: OutputAssignment,
                                    pair: AccessibilityChannel.HeldSelectionAssociation.Pair) -> Bool {
        guard Self.current === self, Self.outputLeafPermission != nil,
              nameGoals.isEmpty, inputTask == nil, sendTask == nil,
              let task = outputTask, plan.canonicalPlanID != nil, plan.canonicalDigest != nil,
              plan.steps.count == 1, let step = plan.steps.first, supports(step),
              (task.before == .stereoOutput && task.desired == .noOutput)
                || (task.before == .noOutput && task.desired == .stereoOutput) else { return false }
        let held = outputPair ?? task.pair
        guard held.track.matches(pair.track), held.strip.matches(pair.strip),
              pair.track.document.utf8.elementsEqual(document.utf8),
              pair.strip.document.utf8.elementsEqual(document.utf8) else { return false }
        if outputAttempted {
            // performOutput consumes the single inverse before entering the
            // scalar; an acknowledgement without independent verification is not enough.
            return outputApplied && outputInverseConsumed
                && before == task.desired && destination == task.before
        }
        return !outputInverseConsumed && before == task.before && destination == task.desired
    }

    /// A matching input may observe only this same pair's independently verified output effect.
    /// This is not an input write/inverse capsule, and an output acknowledgement is insufficient.
    func verifiedMatchingInputOutput(at pair: AccessibilityChannel.HeldSelectionAssociation.Pair) -> OutputAssignment? {
        guard hasMatchingInputGoal, nameGoals.isEmpty, let input = inputTask, let output = outputTask,
              outputAttempted, outputApplied, !outputInverseConsumed,
              plan.steps.count == 1, plan.steps.first?.operationID == .mixerSetOutputVerified,
              input.reference == output.reference, input.mixerRef == output.mixerRef,
              input.pair.track.matches(pair.track),
              (outputPair ?? output.pair).track.matches(pair.track),
              (outputPair ?? output.pair).strip.matches(pair.strip) else { return nil }
        return output.desired
    }

    /// Read continuity only, after the output's mandatory independent verification.
    /// The reader must still establish the current input control and checked Bus.
    func verifiedMatchingInputOutputRenewal() -> AccessibilityChannel.OriginalHeaderSourceRenewal? {
        guard let source = outputRenewal,
              verifiedMatchingInputOutput(at: source.pair) != nil,
              source.permits(runtime: source.pair.track.runtime) else { return nil }
        return source
    }

    func sendRemovalCustody(for step: SagaStep) -> (AccessibilityChannel.HeldSelectionAssociation.Pair,
        AXLogicProElements.AssignedSendMenuControl, [SendSlotObservation])? {
        guard let task = sendTask, step.operationID == .mixerSetSendOutputVerified,
              supports(step), plan.canonicalPlanID != nil,
              plan.canonicalDigest != nil else { return nil }
        return (task.pair, task.control, task.footprint)
    }

    var requiresCombinedOutputSendHandoff: Bool {
        guard let output = outputTask, let send = sendTask else { return false }
        return output.reference == send.reference && output.mixerRef == send.mixerRef
            && output.pair.track.matches(send.pair.track) && output.pair.strip.matches(send.pair.strip)
            && plan.steps.count == 2
            && plan.steps[0].operationID == .mixerSetOutputVerified
            && plan.steps[1].operationID == .mixerSetSendOutputVerified
    }

    var combinedOutputWasAttempted: Bool {
        requiresCombinedOutputSendHandoff && outputAttempted
    }

    struct CombinedOutputSourceHandoff: Sendable {
        let registered: AccessibilityChannel.HeldSelectionAssociation.Pair
        let current: AccessibilityChannel.HeldSelectionAssociation.Pair
        let menuScope: AccessibilityChannel.HeldSelectionAssociation?
    }

    /// The Output writer may have retired the registry-bound source before the
    /// mandatory Send writer runs. Preserve its exact typed original/current
    /// effect as request-local history; the Send before-read must still renew
    /// and revalidate the actual current source/control before its own write.
    func combinedOutputSourceHandoffForSend() -> CombinedOutputSourceHandoff? {
        guard requiresCombinedOutputSendHandoff, let output = outputTask,
              outputAttempted, outputApplied, !outputInverseConsumed,
              let writer = combinedOutputWriterPair, let current = outputPair,
              let checked = checkedOutputEffect, checked.assignment == output.desired,
              checked.effect.original.strip.matches(writer.strip),
              checked.effect.original.track.matches(writer.track),
              checked.effect.current.strip.matches(current.strip),
              checked.effect.current.track.matches(current.track) else { return nil }
        return .init(registered: output.pair, current: current, menuScope: outputProof)
    }

    /// The preceding Output step may redraw the exact approved source. Its
    /// independently checked effect can hand only that renewed pair and the
    /// still-captured Send footprint into the mandatory Send before-read.
    func combinedSendCustodyAfterOwnedOutput() async -> (AccessibilityChannel.HeldSelectionAssociation.Pair,
        AXLogicProElements.AssignedSendMenuControl)? {
        guard requiresCombinedOutputSendHandoff, let output = outputTask, let task = sendTask,
              outputAttempted, outputApplied, !outputInverseConsumed,
              checkedOutputEffect?.assignment == output.desired,
              let pair = outputPair, pair.track.matches(task.pair.track),
              outputProof?.permitsRead() == true,
              await outputReading() == output.desired,
              let current = AXLogicProElements.assignedSendMenuControl(in: pair.strip.strip,
                ordinal: task.ordinal, runtime: pair.track.runtime.ax),
              let slots = AXLogicProElements.sendSlotObservations(in: pair.strip.strip,
                runtime: pair.track.runtime.ax), slots == task.footprint,
              await projectIsCurrent(allowPendingCancellation: true) else { return nil }
        combinedSendControl = current
        return (pair, current)
    }

    /// A Send after-read is the aggregate receipt for this two-step plan. Carry
    /// its actual owned source/control into compensation only while the main
    /// Output and every protected field remain exact at that same boundary.
    func retainCombinedSendRead(
        source: AccessibilityChannel.OriginalHeaderSourceRenewal,
        control: AXLogicProElements.AssignedSendMenuControl,
        ownedChange: AccessibilityChannel.ChangedSendObservation?
    ) async -> Bool {
        guard requiresCombinedOutputSendHandoff, let output = outputTask, let task = sendTask,
              outputAttempted, outputApplied, !outputInverseConsumed,
              let prior = outputPair, source.original.matches(prior.strip),
              source.originalTrack.matches(prior.track), source.pair.track.matches(task.pair.track),
              source.permits(runtime: source.pair.track.runtime), control.ordinal == task.ordinal,
              let current = AXLogicProElements.assignedSendMenuControl(in: source.pair.strip.strip,
                ordinal: task.ordinal, runtime: source.pair.track.runtime.ax), control.matches(current),
              let slots = AXLogicProElements.sendSlotObservations(in: source.pair.strip.strip,
                runtime: source.pair.track.runtime.ax),
              AccessibilityChannel.ChangedSendObservation.protectedSlots(slots, ordinal: task.ordinal)
                == AccessibilityChannel.ChangedSendObservation.protectedSlots(task.footprint, ordinal: task.ordinal)
        else { return false }
        let previousPair = outputPair, previousRenewal = outputRenewal, previousProof = outputProof
        outputPair = source.pair; outputRenewal = source; outputProof = source.observation
        var accepted = false
        defer {
            if !accepted {
                outputPair = previousPair; outputRenewal = previousRenewal; outputProof = previousProof
            }
        }
        guard outputFootprintHeld(pair: source.pair, assignment: output.desired,
                taskOverride: output, ownedSendChange: ownedChange) else { return false }
        let checked = await AXMixerStripBinding.$current.withValue(source.pair.strip) {
            await AXMixerStripBinding.$outputAssociation.withValue(source.pair) {
                await AccessibilityChannel.getOutputObservation(runtime: source.pair.track.runtime, readingOriginalScope: source.observation)
            }
        }
        guard checked.assignment == output.desired,
              outputFootprintHeld(pair: source.pair, assignment: output.desired,
                taskOverride: output, ownedSendChange: ownedChange),
              source.permits(runtime: source.pair.track.runtime),
              await projectIsCurrent(allowPendingCancellation: true) else { return false }
        combinedSendControl = current
        accepted = true
        return true
    }

    /// A removal receipt has no assigned Send control left to retain. Its
    /// request-local empty-slot proof still has to carry the aggregate Output
    /// and protected footprint check at the same final read boundary.
    func retainCombinedSendRemovalRead(_ removed: AccessibilityChannel.RemovedSendObservation) async -> Bool {
        let source = removed.source
        guard requiresCombinedOutputSendHandoff, let output = outputTask, let task = sendTask,
              task.desired == nil, outputAttempted, outputApplied, !outputInverseConsumed,
              let prior = outputPair, source.original.matches(prior.strip),
              source.originalTrack.matches(prior.track), source.pair.track.matches(task.pair.track),
              removed.checkedDestination == task.before,
              AXLocalePolicy.isOnlyPostFader(removed.nonRoutingChecks),
              task.footprint.contains(removed.before), removed.before.ordinal == task.ordinal,
              source.permits(runtime: source.pair.track.runtime),
              removed.permits(runtime: source.pair.track.runtime) else { return false }
        let previousPair = outputPair, previousRenewal = outputRenewal, previousProof = outputProof
        outputPair = source.pair; outputRenewal = source; outputProof = source.observation
        var accepted = false
        defer {
            if !accepted {
                outputPair = previousPair; outputRenewal = previousRenewal; outputProof = previousProof
            }
        }
        guard outputFootprintHeld(pair: source.pair, assignment: output.desired,
                taskOverride: output, ownedSendRemoval: removed) else { return false }
        let checked = await AXMixerStripBinding.$current.withValue(source.pair.strip) {
            await AXMixerStripBinding.$outputAssociation.withValue(source.pair) {
                await AccessibilityChannel.getOutputObservation(runtime: source.pair.track.runtime, readingOriginalScope: source.observation)
            }
        }
        guard checked.assignment == output.desired,
              outputFootprintHeld(pair: source.pair, assignment: output.desired,
                taskOverride: output, ownedSendRemoval: removed),
              source.permits(runtime: source.pair.track.runtime),
              removed.permits(runtime: source.pair.track.runtime),
              await projectIsCurrent(allowPendingCancellation: true) else { return false }
        accepted = true
        return true
    }

    /// Discover header witnesses in the existing independent read budget, not
    /// the route-write budget. These are hints for a later actual input read,
    /// never cached Bus values, renewed public references or write authority.
    func prepareSendInputPeerHeaders(at original: AccessibilityChannel.HeldSelectionAssociation.Pair,
        menuScope: inout AccessibilityChannel.HeldSelectionAssociation?) async -> Bool {
        menuScope = outputProof
        let parentHelpGuard = AXHelpers.HelpReadGuard.current
        guard parentHelpGuard?.stopped != true else { return false }
        guard let task = sendTask, case .bus(let before) = task.before else { return true }
        let buses: [Int]
        if case .bus(let after)? = task.desired, before != after { buses = [before, after] }
        else if task.desired == .stereoOutput { buses = [before] }
        else { return true }
        if sendInputPeerHeadersPrepared { return true }
        sendInputPeerHeadersPrepared = true
        guard original.track.matches(task.pair.track), await projectIsCurrent(allowPendingCancellation: true) else { return false }
        let runtime = original.track.runtime
        guard let proof = AccessibilityChannel.HeldSelectionAssociation(window: original.track.window,
            logic: runtime, expectedProject: nil, requiresProjectReference: false,
            allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true, retainedMixerSource: original.strip), proof.permitsRead() else { return true }
        var receiverCandidates: [AXMixerStripBinding.Binding] = []
        var candidateBuses = Set<Int>()
        for row in task.capture.channelStrips {
            guard let slot = row.inputSlotBinding, !slot.owner.matches(task.pair.strip),
                  CFEqual(slot.owner.window, proof.window), CFEqual(slot.owner.mixer, proof.mixer),
                  slot.owner.document.utf8.elementsEqual(proof.document.utf8),
                  proof.strips.filter({ CFEqual($0, slot.owner.strip) }).count == 1,
                  RoutingGraphPublication.classifyOutputLabel(slot.source).0 == .bus,
                  let bus = RoutingGraphPublication.classifyOutputLabel(slot.source).1,
                  buses.contains(bus) else { continue }
            receiverCandidates.append(slot.owner)
            candidateBuses.insert(bus)
        }
        // These captured owners only bound optional relationship discovery.
        // Current checked Bus inputs and the deciding writer remain mandatory.
        let requestedReceivers = buses.allSatisfy({ candidateBuses.contains($0) }) ? receiverCandidates : nil
        if let requestedReceivers, let fresh = task.capture.freshPopulation,
           Self.passiveSourceRoster(task.pair, proof: proof, receivers: requestedReceivers,
                                    associations: fresh.selectionAssociations) != nil {
            // No captured receiver header to challenge. The writer still checks
            // both physical receiver inputs and the original source.
            menuScope = proof
            sendInputPeerHeaders = [original.track]
            return true
        }
        let focus = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
        focus.retainAssociation(proof)
        let observed = await AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: true, stop: {
            parentHelpGuard?.permits() == false || !focus.permits()
        })) {
            await AccessibilityChannel.renewSourceThroughOriginalHeader(original, original: original.strip,
                runtime: runtime, sourceDisposition: .readObservation,
                observingReadFocus: { focus.retainAssociation($0) }, observingPeerStrips: requestedReceivers)
        }
        guard observed.effects.restoration == "restored", let renewed = observed.source,
              renewed.pair.strip.matches(original.strip), renewed.pair.track.matches(original.track),
              renewed.permits(runtime: runtime) else { return observed.effects.attempted.isEmpty }
        menuScope = renewed.observation
        var headers: [AXTrackBinding.Binding] = []
        var covered = Set<Int>()
        for row in task.capture.channelStrips {
            guard let slot = row.inputSlotBinding, !slot.owner.matches(task.pair.strip),
                  RoutingGraphPublication.classifyOutputLabel(slot.source).0 == .bus,
                  let bus = RoutingGraphPublication.classifyOutputLabel(slot.source).1, buses.contains(bus),
                  slot.owner.currentIndex(runtime: runtime) != nil else { continue }
            // Only exact native owner correspondence identifies its original
            // header. A missing/ambiguous pair leaves ordinary discovery intact.
            let pairs = renewed.observedPairs.filter { $0.strip.matches(slot.owner) }
            guard pairs.count == 1, let pair = pairs.first else { return true }
            if !headers.contains(where: { $0.matches(pair.track) }) { headers.append(pair.track) }
            covered.insert(bus)
        }
        if buses.allSatisfy({ covered.contains($0) }) { sendInputPeerHeaders = headers }
        return true
    }

    /// A caption admits only a candidate. All involved Bus endpoints and the source's
    /// loop-safety input must be independently checked before either route press.
    /// A read may retire native controls. Only its actual original-header
    /// renewal plus complete singleton correspondence can carry read custody;
    /// this is not a route effect, inverse or registry/reference renewal.
    struct SendReadCustody: Sendable {
        let pair: AccessibilityChannel.HeldSelectionAssociation.Pair
        let control: AXLogicProElements.AssignedSendMenuControl
        let renewal: AccessibilityChannel.OriginalHeaderSourceRenewal?
        var checkedPeerHeaders: [AXTrackBinding.Binding]? = nil
        var continuedChange: AccessibilityChannel.ChangedSendObservation? = nil
    }

    func sendBusInputsCurrent(at originalPair: AccessibilityChannel.HeldSelectionAssociation.Pair,
        control: AXLogicProElements.AssignedSendMenuControl,
        expected: OutputAssignment,
        ownedChange: AccessibilityChannel.ChangedSendObservation? = nil,
        corroboratingBeforeInWriter: SendRemovalSagaAdapter.RequiredBeforeState? = nil) async -> SendReadCustody? {
        guard let task = sendTask, case .bus(let before) = task.before else {
            return .init(pair: originalPair, control: control, renewal: nil)
        }
        let buses: [Int]
        if case .bus(let after)? = task.desired, before != after { buses = [before, after] }
        else if task.desired == .stereoOutput { buses = [before] }
        else { return .init(pair: originalPair, control: control, renewal: nil) }
        // Both admitted Bus departures must renew the actual original input
        // owner after popup cleanup; the destination kind does not preserve it.
        var stage = "initial_custody", accepted = false
        var sourceCheckpoint = "not_checked"
        defer {
            if !accepted {
                Log.info("Canonical Send input read refused at \(stage), source_current=\(sourceCheckpoint)", subsystem: "saga")
            }
        }
        let priorSource = ownedChange?.source
        guard ownedChange.map({ $0.permits(runtime: originalPair.track.runtime)
            && $0.control.matches(control) && $0.checkedBefore == task.before && $0.checkedAfter == expected
            && expected == task.desired
            && AccessibilityChannel.ChangedSendObservation.protectedSlots($0.footprint, ordinal: task.ordinal)
                == AccessibilityChannel.ChangedSendObservation.protectedSlots(task.footprint, ordinal: task.ordinal)
        }) ?? true else { return nil }
        guard priorSource.map({ $0.pair.strip.matches(originalPair.strip)
                && $0.pair.track.matches(originalPair.track) && $0.originalTrack.matches(task.pair.track)
                && $0.permits(runtime: originalPair.track.runtime) }) ?? true,
              [task.before, task.desired].contains(expected),
              await projectIsCurrent(allowPendingCancellation: true), originalPair.track.matches(task.pair.track),
              let capturedSource = task.capture.channelStrips.first(where: {
                  $0.physicalBinding?.matches(task.pair.strip) == true
              }), let own = capturedSource.inputObservation,
              let proof = AccessibilityChannel.HeldSelectionAssociation(window: originalPair.track.window,
                logic: originalPair.track.runtime, expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true, retainedMixerSource: originalPair.strip),
              proof.hasOriginalSourceFocus(originalPair.strip),
              CFEqual(proof.headers[proof.originalIndex], originalPair.track.header),
              CFEqual(proof.mixer, originalPair.strip.mixer), proof.document.utf8.elementsEqual(document.utf8),
              proof.permitsRead() else { return nil }
        proof.retainCensusLabels(task.capture.channelStrips)
        proof.retainCensusLabels()
        var pair = originalPair
        var renewal: AccessibilityChannel.OriginalHeaderSourceRenewal?
        var roster = priorSource
        let runtime = originalPair.track.runtime
        func accept(_ observed: AccessibilityChannel.OriginalHeaderSourceRenewal,
                    from prior: AccessibilityChannel.HeldSelectionAssociation.Pair) -> Bool {
            // The handoff itself checks this exact renewal before and after
            // its current native header/strip reads. No native observation or
            // action separates that entry check from these pure CF matches.
            guard observed.original.matches(prior.strip), observed.originalTrack.matches(prior.track),
                  let primary = observed.sourceForOriginalHeader(originalPair, runtime: runtime) else { return false }
            pair = primary.pair; renewal = primary; roster = primary
            return true
        }
        // The read scope may have bound a redraw. Then the source, its peers and the native
        // controls are new, and the renewed footprint below compares every route and value.
        func followRedraw() -> Bool {
            let scope = roster?.observation ?? proof
            guard scope.hasRetiredStrips else { return true }
            let next: AccessibilityChannel.OriginalHeaderSourceRenewal?
            if let roster {
                guard let current = roster.current(runtime: runtime) else { return false }
                if current === roster { return true }
                next = current.sourceForOriginalHeader(originalPair, runtime: runtime)
            } else {
                let held = AccessibilityChannel.HeldSelectionAssociation.Pair(track: pair.track,
                    strip: proof.successor(of: pair.strip), source: pair.source)
                guard let index = held.strip.currentIndex(in: proof) else { return false }
                let current = AccessibilityChannel.OriginalHeaderSourceRenewal(pair: held, index: index,
                    original: originalPair.strip, originalTrack: originalPair.track, observation: proof,
                    observedPairs: [held])
                next = current.permits(runtime: runtime) ? current : nil
            }
            guard let next else { return false }
            pair = next.pair; renewal = next; roster = next
            return true
        }
        func sourceCurrent() -> Bool {
            do { try SessionPopulationObservation.requireOwnedAcquisition() }
            catch { sourceCheckpoint = "acquisition:\(error)"; return false }
            sourceCheckpoint = "source_header"
            guard pair.track.currentIndex(in: roster?.observation ?? proof) != nil else { return false }
            sourceCheckpoint = "source_redraw"
            guard followRedraw() else { return false }
            sourceCheckpoint = "source_strip"
            guard pair.strip.currentIndex(in: roster?.observation ?? proof) != nil else { return false }
            sourceCheckpoint = "complete_population"
            guard let census = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: pair.strip.mixer,
                    runtime: runtime.ax)?.strips, census.count == task.capture.channelStrips.count else { return false }
            if let roster {
                sourceCheckpoint = "read_renewal"
                guard roster.permits(runtime: runtime) else { return false }
                sourceCheckpoint = "renewed_population"
                guard census.count == roster.observation.strips.count,
                      zip(census, roster.observation.strips).allSatisfy({ CFEqual($0, $1) }) else { return false }
                sourceCheckpoint = "current"
                return true
            }
            sourceCheckpoint = "captured_control"
            guard let current = AXLogicProElements.assignedSendMenuControl(in: pair.strip.strip,
                    ordinal: task.ordinal, runtime: runtime.ax), control.matches(current) else { return false }
            sourceCheckpoint = "captured_population"
            guard zip(census, task.capture.channelStrips).allSatisfy({ current, captured in
                    guard let owner = captured.physicalBinding else { return false }
                    return CFEqual(current, owner.matches(task.pair.strip) ? pair.strip.strip : owner.strip)
                  }) else { return false }
            sourceCheckpoint = "original_read_scope"
            guard proof.permitsRead() else { return false }
            sourceCheckpoint = "current"
            return true
        }
        let inputFocus = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
        return await AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: true, stop: {
            !inputFocus.permits() && !proof.permitsRead()
        }), operation: { [self] in
            guard sourceCurrent() else { return nil }
            if Self.openedNoMenu(task.capture) {
                stage = "source_output_menu"
                let source = pair
                let reading = await AXMixerStripBinding.$current.withValue(source.strip) {
                    await AXMixerStripBinding.$outputAssociation.withValue(source) {
                        await AccessibilityChannel.getOutputObservation(runtime: runtime,
                            readingOriginalScope: roster?.observation ?? proof,
                            observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) })
                    }
                }
                if outputMenuProvesInputs(buses, capture: task.capture, captured: task.pair, at: pair, reading: reading),
                   sourceCurrent(), renewal == nil,
                   let current = AXLogicProElements.assignedSendMenuControl(in: pair.strip.strip,
                       ordinal: task.ordinal, runtime: runtime.ax), control.matches(current),
                   await projectIsCurrent(allowPendingCancellation: true) {
                    accepted = true
                    // No receiver was visited, so the writer has only this source to renew.
                    return .init(pair: pair, control: control, renewal: nil, checkedPeerHeaders: [pair.track])
                }
                guard sourceCurrent() else { return nil }
            }
            let originalMixerGeometry = proof.observedMixerViewportGeometry()
            switch own.state {
            case .unreadable: return nil
            case .noSlot:
                guard AXLogicProElements.inputSlotRead(in: pair.strip.strip, runtime: runtime.ax).reading == .noSlot else { return nil }
            case .observedSource:
                stage = "source_input"
                let held = task.capture.freshPopulation?.checkedInputs.filter { $0.receiver.matches(task.pair.strip) } ?? []
                guard let expectedInput = Self.proposedInput(capturedSource, held: held), case .physical = expectedInput,
                      let original = capturedSource.inputSlotBinding else { return nil }
                let slot = AXLogicProElements.inputSlotRead(in: pair.strip.strip, runtime: runtime.ax)
                guard case .source(let label) = slot.reading, let nativeControl = slot.control,
                      label.utf8.elementsEqual(original.source.utf8) else { return nil }
                let prior = pair
                let current = AXMixerInputSlotBinding(owner: pair.strip, control: nativeControl, source: label)
                let inputReadScope = roster?.observation ?? proof
                let read = await AXMixerStripBinding.$current.withValue(pair.strip) {
                    await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                        await AccessibilityChannel.getCheckedInputObservation(runtime: runtime,
                            restoringMixerGeometry: originalMixerGeometry,
                            observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) },
                            observingRenewedFocus: { inputFocus.retainAssociation($0) },
                            refreshingOriginalSourceAfterCleanup: true,
                            observingPeerHeaders: sendInputPeerHeaders,
                            readingOriginalScope: inputReadScope)
                    }
                }
                stage = "source_input_assignment"
                guard read.inputAssignment == expectedInput else {
                    Log.info("Canonical Send source checked input refused: \(read.result.message)", subsystem: "saga")
                    return nil
                }
                if let observed = read.inputRenewal {
                    stage = "source_input_renewal"
                    guard accept(observed, from: prior),
                          read.inputSlot?.owner.matches(pair.strip) == true,
                          read.inputSlot?.source.utf8.elementsEqual(original.source.utf8) == true else { return nil }
                } else {
                    stage = "source_input_control"
                    guard Self.checkedInputAgrees(read.inputSlot, with: current) else { return nil }
                }
                stage = "source_input_bookend"
                guard sourceCurrent() else { return nil }
            }
            var checkedPeerHeaders: [AXTrackBinding.Binding] = []
            for bus in buses {
                stage = "receiver_\(bus)"
                var checked = false
                var candidates: [(AccessibilityChannel.HeldSelectionAssociation.Pair?, AXMixerInputSlotBinding)] = []
                // A still-current captured control needs no adoption. A selected-
                // scope capture may have no association for any other header.
                for receiver in task.capture.channelStrips {
                    guard let slot = receiver.inputSlotBinding, !slot.owner.matches(task.pair.strip),
                          RoutingGraphPublication.classifyOutputLabel(slot.source).0 == .bus,
                          RoutingGraphPublication.classifyOutputLabel(slot.source).1 == bus else { continue }
                    let owner = (roster?.observation ?? proof).successor(of: slot.owner)
                    guard owner.currentIndex(runtime: runtime) != nil else { continue }
                    // Keep a current roster pair for this exact native owner
                    // before deduplicating candidates. Its input read can retire
                    // it even when the selected capture never associated it.
                    let observed = roster?.observedPairs.filter { $0.strip.matches(owner) } ?? []
                    guard observed.count <= 1 else { return nil }
                    let prior = observed.first
                        ?? task.capture.freshPopulation?.selectionAssociations.first { $0.strip.matches(slot.owner) }
                    stage = "receiver_\(bus)_captured_control"
                    let native = AXLogicProElements.inputSlotRead(in: owner.strip, runtime: runtime.ax)
                    guard case .source(let label) = native.reading, label.utf8.elementsEqual(slot.source.utf8),
                          let nativeControl = native.control else { return nil }
                    candidates.append((prior, .init(owner: owner, control: nativeControl, source: label)))
                }
                var inputPeerHeaders = candidates.compactMap { $0.0?.track }
                if let roster {
                    stage = "receiver_\(bus)_roster"
                    guard roster.permits(runtime: runtime) else { return nil }
                    for current in roster.observedPairs {
                        guard !current.track.matches(task.pair.track),
                              !candidates.contains(where: { $0.1.owner.matches(current.strip) }),
                              roster.observedPairs.filter({ $0.strip.matches(current.strip) }).count == 1 else { continue }
                        let native = AXLogicProElements.inputSlotRead(in: current.strip.strip, runtime: runtime.ax)
                        guard case .source(let label) = native.reading, let nativeControl = native.control,
                              RoutingGraphPublication.classifyOutputLabel(label).0 == .bus,
                              let peerBus = RoutingGraphPublication.classifyOutputLabel(label).1,
                              buses.contains(peerBus) else { continue }
                        // These headers already have actual native pair witnesses.
                        // Their current input labels only choose needed discovery;
                        // the checked input readers still decide every Bus fact.
                        if !inputPeerHeaders.contains(where: { $0.matches(current.track) }) {
                            inputPeerHeaders.append(current.track)
                        }
                        guard peerBus == bus else { continue }
                        // This is an actual current positive receiver candidate,
                        // not a label join to a retired peer ref. Its owned menu
                        // must independently prove the Bus before it is usable.
                        candidates.append((current, .init(owner: current.strip, control: nativeControl, source: label)))
                    }
                }
                stage = "receiver_\(bus)_candidates"
                Log.info("Canonical Send receiver \(bus): candidates=\(candidates.count),paired=\(candidates.filter { $0.0 != nil }.count),roster=\(roster?.observedPairs.count ?? 0)", subsystem: "saga")
                for (currentPair, currentSlot) in candidates {
                    stage = "receiver_\(bus)_pre_read"
                    guard sourceCurrent(), currentSlot.owner.currentIndex(runtime: runtime) != nil else { return nil }
                    let owner = currentSlot.owner
                    let inputReadScope = roster?.observation ?? proof
                    stage = "receiver_\(bus)_native_read"
                    let read = await AXMixerStripBinding.$current.withValue(owner) {
                        await AXMixerStripBinding.$outputAssociation.withValue(currentPair) {
                            await AccessibilityChannel.getInputBusObservation(runtime: runtime,
                                requiringOriginalInputControl: currentSlot,
                                restoringMixerGeometry: originalMixerGeometry,
                                observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) },
                                observingRenewedFocus: { inputFocus.retainAssociation($0) },
                                refreshingOriginalSourceAfterCleanup: currentPair != nil,
                                observingPeerHeaders: inputPeerHeaders.isEmpty ? nil : inputPeerHeaders,
                                readingOriginalScope: inputReadScope)
                        }
                    }
                    stage = "receiver_\(bus)_assignment"
                    guard read.assignment == .bus(bus) else {
                        Log.info("Canonical Send receiver checked input refused: \(read.result.message)", subsystem: "saga")
                        return nil
                    }
                    if let observed = read.inputRenewal {
                        stage = "receiver_\(bus)_renewal"
                        guard let currentPair, accept(observed, from: currentPair),
                              read.inputSlot?.owner.matches(observed.pair.strip) == true else { return nil }
                    } else {
                        stage = "receiver_\(bus)_control"
                        guard Self.checkedInputAgrees(read.inputSlot, with: .init(
                            owner: inputReadScope.successor(of: currentSlot.owner),
                            control: currentSlot.control, source: currentSlot.source)) else { return nil }
                    }
                    stage = "receiver_\(bus)_source_bookend"
                    guard sourceCurrent() else { return nil }
                    if let currentPair, !checkedPeerHeaders.contains(where: { $0.matches(currentPair.track) }) {
                        checkedPeerHeaders.append(currentPair.track)
                    }
                    checked = true
                    break
                }
                guard checked else { return nil }
            }
            guard sourceCurrent() else { return nil }
            let finalControl: AXLogicProElements.AssignedSendMenuControl
            var continuedChange: AccessibilityChannel.ChangedSendObservation?
            if let renewal {
                // Input cleanup may propagate the name already written by this
                // plan. Continue that actual owned effect before comparing the
                // footprint or asking the deciding Send leaf to corroborate it.
                stage = "renewed_owned_name"
                if hasMatchingNameGoals, !(await renewNameAfterSend(renewal)) { return nil }
                stage = "renewed_footprint"
                // The actual whole-census renewal authenticates new physical owners;
                // frozen complete values still decide their preservation.
                outputPair = pair; outputRenewal = renewal; outputProof = renewal.observation
                let sink: OutputAssignment
                if let output = outputTask, output.reference == task.reference,
                   output.mixerRef == task.mixerRef,
                   output.pair.track.matches(task.pair.track), output.pair.strip.matches(task.pair.strip),
                   outputAttempted, outputApplied, !outputInverseConsumed,
                   checkedOutputEffect?.assignment == output.desired {
                    // The preceding Saga step independently retained and read this
                    // exact Output effect. Revalidate that owned value below; never
                    // mistake the frozen pre-plan caption for current state.
                    sink = output.desired
                } else {
                    guard let label = capturedSource.output,
                          let captured = OutputAssignment.observed(slotLabel: label) else { return nil }
                    sink = captured
                }
                guard outputFootprintHeld(pair: pair, assignment: sink,
                        taskOverride: .init(reference: task.reference, mixerRef: task.mixerRef, pair: task.pair,
                            before: sink, desired: sink, capture: task.capture, handle: task.handle),
                        ownedSendChange: ownedChange),
                      let current = AXLogicProElements.assignedSendMenuControl(in: pair.strip.strip,
                        ordinal: task.ordinal, runtime: runtime.ax),
                      let slots = AXLogicProElements.sendSlotObservations(in: pair.strip.strip, runtime: runtime.ax),
                      slots == (ownedChange?.footprint ?? task.footprint),
                      slots.count >= 2, slots.filter({ $0.state == .occupiedUnknownDestination }).count == 1,
                      slots.filter({ $0.state == .observedEmpty }).count == slots.count - 1 else { return nil }
                if let ownedChange {
                    // The verified forward effect, complete protected footprint
                    // and actual original-header Input renewal retain only its
                    // native custody. The deciding inverse already checks the
                    // expected destination and mode at this exact control before
                    // every leaf boundary; do not first open/Cancel another reader.
                    stage = "continued_native_effect"
                    guard let continued = ownedChange.continuingForDecidingInverse(after: renewal,
                        control: current, slots: slots, runtime: runtime) else { return nil }
                    continuedChange = continued
                    finalControl = current
                    Log.info("Canonical Send inverse retained its owned effect for the deciding popup", subsystem: "saga")
                } else if let before = corroboratingBeforeInWriter,
                   sendNameUsesInputFootprint, expected == task.before {
                    // These are the actual independent Saga read's expectations,
                    // not write authority. The deciding writer checks them again
                    // in its own popup at this exact renewed native control.
                    stage = "deciding_send_before_state"
                    guard before.footprint == slots,
                          AXLocalePolicy.isOnlyPostFader(before.nonRoutingChecks),
                          sourceCurrent() else { return nil }
                    finalControl = current
                } else {
                    let read = await AXMixerStripBinding.$current.withValue(pair.strip) {
                        await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                            await AccessibilityChannel.getOutputObservation(runtime: runtime, sendOrdinal: task.ordinal,
                                requiringOriginalSendControl: current,
                                readingOriginalScope: renewal.observation,
                                observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) })
                        }
                    }
                    stage = "renewed_checked_send"
                    guard read.assignment == expected, read.sendControl?.matches(current) == true,
                          AXLocalePolicy.isOnlyPostFader(read.sendNonRoutingChecks),
                          let final = AXLogicProElements.assignedSendMenuControl(in: pair.strip.strip,
                            ordinal: task.ordinal, runtime: runtime.ax), current.matches(final),
                          AXLogicProElements.sendSlotObservations(in: pair.strip.strip, runtime: runtime.ax) == slots,
                          sourceCurrent() else { return nil }
                    finalControl = final
                }
            } else { finalControl = control }
            stage = "final_custody"
            guard await projectIsCurrent(allowPendingCancellation: true), sourceCurrent() else { return nil }
            if renewal != nil, requiresCombinedOutputSendHandoff,
               outputAttempted, outputApplied, !outputInverseConsumed {
                // The Bus prerequisite read renewed this exact source/control
                // after the owned Output. Keep only the request-local baseline
                // needed by a later Output inverse; do not renew public refs.
                combinedSendControl = finalControl
            }
            accepted = true
            return .init(pair: pair, control: finalControl, renewal: renewal,
                checkedPeerHeaders: checkedPeerHeaders.isEmpty ? nil : checkedPeerHeaders,
                continuedChange: continuedChange)
        })
    }

    /// A later Send failure may run before this plan's Output inverse. The Output
    /// inverse is owned only while the same source's untouched/restored Send is
    /// still exactly at its captured destination, mode, scalars and native control.
    private func combinedSendBaselineCurrentBeforeOutputInverse() async -> Bool {
        guard let task = sendTask, let output = outputTask,
              task.reference == output.reference, task.mixerRef == output.mixerRef,
              task.pair.track.matches(output.pair.track), task.pair.strip.matches(output.pair.strip),
              let pair = outputPair, pair.track.matches(task.pair.track),
              await projectIsCurrent(allowPendingCancellation: true),
              let retainedControl = combinedSendControl ?? Optional(task.control),
              let current = AXLogicProElements.assignedSendMenuControl(in: pair.strip.strip,
                ordinal: task.ordinal, runtime: pair.track.runtime.ax), retainedControl.matches(current),
              AXLogicProElements.sendSlotObservations(in: pair.strip.strip,
                runtime: pair.track.runtime.ax) == task.footprint else { return false }
        let read = await AXMixerStripBinding.$current.withValue(pair.strip) {
            await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                await AccessibilityChannel.getOutputObservation(runtime: pair.track.runtime,
                    sendOrdinal: task.ordinal, requiringOriginalSendControl: current, readingOriginalScope: outputProof)
            }
        }
        guard read.result.isSuccess, read.assignment == task.before,
              read.sendControl?.matches(current) == true,
              AXLocalePolicy.isOnlyPostFader(read.sendNonRoutingChecks),
              let final = AXLogicProElements.assignedSendMenuControl(in: pair.strip.strip,
                ordinal: task.ordinal, runtime: pair.track.runtime.ax), current.matches(final),
              AXLogicProElements.sendSlotObservations(in: pair.strip.strip,
                runtime: pair.track.runtime.ax) == task.footprint,
              await projectIsCurrent(allowPendingCancellation: true) else { return false }
        return true
    }


    /// Continue this plan's already-owned name through its original-header
    /// Send custody. The registry's original strip is never rebound.
    func renewNameAfterSend(_ source: AccessibilityChannel.OriginalHeaderSourceRenewal) async -> Bool {
        guard let task = sendTask else { return false }
        return await renewNameAfterRouting(source, reference: task.reference, pair: task.pair)
    }

    /// After every verified Send of this plan, forward or undo, with or without a name goal.
    /// A Send write draws its strip again (13.0.1, 12-28): the later Output step and the reads
    /// compensation uses start from this renewal, never from the strip it retired.
    func followSendSource(_ source: AccessibilityChannel.OriginalHeaderSourceRenewal, restoring: Bool) {
        guard let pair = Self.laterStepSource(held: nameFootprintTask.map { outputPair ?? $0.pair },
                outputFirst: requiresCombinedOutputSendHandoff, by: source) else { return }
        outputPair = pair; outputRenewal = source; outputProof = source.observation
        // The restored Send is the captured one again; its forward change no longer describes the strip.
        if restoring { allocationSend = nil }
    }

    /// `held` is nil when the plan has no Output footprint to carry on. An Output that ran
    /// before the Send takes the Send's reading over at its own after-read (`retainCombinedSendRead`).
    static func laterStepSource(held: AccessibilityChannel.HeldSelectionAssociation.Pair?, outputFirst: Bool,
                                by source: AccessibilityChannel.OriginalHeaderSourceRenewal)
        -> AccessibilityChannel.HeldSelectionAssociation.Pair? {
        guard let held, !outputFirst else { return nil }
        return continuedSource(held, by: source)
    }

    /// The source a later step starts from after a routing write renewed `held`: that
    /// renewal's pair, when it renews exactly `held` (or already is it). Nothing otherwise.
    static func continuedSource(_ held: AccessibilityChannel.HeldSelectionAssociation.Pair,
                                by source: AccessibilityChannel.OriginalHeaderSourceRenewal)
        -> AccessibilityChannel.HeldSelectionAssociation.Pair? {
        guard source.originalTrack.matches(held.track), source.pair.track.matches(held.track),
              source.original.matches(held.strip) || source.pair.strip.matches(held.strip) else { return nil }
        return source.pair
    }

    func renewNameAfterInput(_ source: AccessibilityChannel.OriginalHeaderSourceRenewal) async -> Bool {
        guard let task = inputTask else { return false }
        if let goal = changedNameGoals.first, nameExecutions[goal.reference]?.ran != true {
            guard changedNameGoals.count == 1, goal.reference == task.reference,
                  source.originalTrack.matches(task.pair.track), let capture = renameCapture,
                  let read = await ExactTrackNameAdapter.renewingCapturedCoupledRead(nameAction(goal), capture: capture,
                    registry: registry, prior: nameExecutions[goal.reference]?.capturedRead, through: source) else { return false }
            nameExecutions[goal.reference, default: .init()].capturedRead = read
        } else {
            guard await renewNameAfterRouting(source, reference: task.reference, pair: task.pair) else { return false }
        }
        if nameFootprintTask != nil {
            outputPair = source.pair; outputRenewal = source; outputProof = source.observation
        }
        return true
    }

    private func renewNameAfterRouting(_ source: AccessibilityChannel.OriginalHeaderSourceRenewal,
        reference: TargetReference, pair: AccessibilityChannel.HeldSelectionAssociation.Pair) async -> Bool {
        guard source.originalTrack.matches(pair.track) else { return false }
        guard let goal = changedNameGoals.first else { return true }
        guard changedNameGoals.count == 1, goal.reference == reference,
              let proof = nameExecutions[goal.reference]?.inverse,
              let renewed = await ExactTrackNameAdapter.renewingOwnedCoupledName(proof, through: source) else { return false }
        nameExecutions[goal.reference, default: .init()].inverse = renewed
        return true
    }

    func inputNameEffect(at source: AccessibilityChannel.HeldSelectionAssociation.Pair) -> ExactTrackNameAdapter.VerifiedNameEffect? {
        guard let task = inputTask, changedNameGoals.count == 1, let goal = changedNameGoals.first,
              goal.reference == task.reference, source.track.matches(task.pair.track),
              let effect = nameExecutions[goal.reference]?.inverse.flatMap(ExactTrackNameAdapter.recordedNameEffect),
              effect.matches(source), effect.trackName.utf8.elementsEqual(goal.name.utf8),
              case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: source.track.header, runtime: source.track.runtime.ax),
              name.utf8.elementsEqual(effect.trackName.utf8),
              case .success(let stripName?) = AXPluginInstanceIdentity.stripNameResult(source.strip.strip, runtime: source.track.runtime.ax),
              stripName.utf8.elementsEqual(effect.stripName.utf8),
              source.track.currentIndex() != nil, source.strip.currentIndex(runtime: source.track.runtime) != nil else { return nil }
        return effect
    }

    func inputNameHeld(at source: AccessibilityChannel.HeldSelectionAssociation.Pair) -> Bool {
        guard hasMatchingNameGoals else { return true }
        if !changedNameGoals.isEmpty { return inputNameEffect(at: source) != nil }
        // The input adapter still proves the original source/control and full
        // captured footprint. An unchanged name is corroboration, not an effect
        // receipt or permission to replace the name baseline.
        guard nameGoals.count == 1, let goal = nameGoals.first, let task = inputTask,
              goal.reference == task.reference, source.track.matches(goal.binding),
              goal.before.utf8.elementsEqual(goal.name.utf8),
              case .success(let name?) = AXValueExtractors.extractTrackNameResult(
                from: source.track.header, runtime: source.track.runtime.ax),
              name.utf8.elementsEqual(goal.name.utf8) else { return false }
        return source.track.currentIndex() != nil && source.strip.currentIndex(runtime: source.track.runtime) != nil
    }

    /// Historical inspection expiry does not erase an actual coupled name effect.
    /// This supplies only the original read pair; Send state and receivers still
    /// need their independent reads and deciding checks.
    func sendReadPairAfterOwnedName(reference: TargetReference, source: AXMixerStripBinding.Binding) async
        -> AccessibilityChannel.HeldSelectionAssociation.Pair? {
        guard let task = sendTask, reference == task.mixerRef,
              case .bus(let before) = task.before, case .bus(let after)? = task.desired, before != after,
              changedNameGoals.count == 1, let goal = changedNameGoals.first, goal.reference == task.reference,
              let owned = nameExecutions[goal.reference]?.inverse,
              ExactTrackNameAdapter.recordedNameEffect(owned)?.matches(task.pair) == true,
              await cache.retainedInspection(id: task.capture.captureID) == nil,
              task.capture.targetSnapshot == (await registry.currentSnapshot),
              let track = await registry.resolve(task.reference), track.kind == .track,
              track.physicalTrack?.matches(task.pair.track) == true,
              await projectIsCurrent(allowPendingCancellation: true), sendNameHeld(at: source) else { return nil }
        return task.pair
    }

    var sendNameUsesInputFootprint: Bool {
        guard nameGoals.count == 1, changedNameGoals.count == 1,
              let goal = changedNameGoals.first, let task = sendTask,
              goal.reference == task.reference, goal.binding.matches(task.pair.track),
              case .bus(let before) = task.before, case .bus(let after)? = task.desired else { return false }
        return before != after
    }

    /// Check this plan's actual name effect before read-only Input acquisition.
    /// Its complete protected footprint is checked in the resulting native
    /// renewal; without that renewal the caller must keep the full name read.
    func sendNameSourceCurrent(at pair: AccessibilityChannel.HeldSelectionAssociation.Pair) async -> Bool {
        guard sendNameUsesInputFootprint, FeatureFlags.adr004MutationSaga,
              let task = sendTask, let goal = changedNameGoals.first,
              pair.track.matches(task.pair.track),
              await projectIsCurrent(), await registry.resolveCurrentProject(projectRef) != nil,
              let target = await registry.resolve(goal.reference), target.kind == .track,
              target.physicalTrack?.matches(goal.binding) == true,
              target.descriptor.trackName.utf8.elementsEqual(goal.name.utf8),
              originalSelectionHeld(), sendNameHeld(at: pair.strip),
              let effect = nameExecutions[goal.reference]?.inverse.flatMap(ExactTrackNameAdapter.recordedNameEffect),
              goal.mixerRef == nil || effect.stripName.utf8.elementsEqual(goal.name.utf8),
              let after = await registry.resolve(goal.reference),
              after.physicalTrack?.matches(goal.binding) == true,
              after.descriptor.trackName.utf8.elementsEqual(goal.name.utf8),
              await projectIsCurrent(), originalSelectionHeld() else { return false }
        return true
    }

    /// Corroborate the owned name at the actual Send leaf, not just before
    /// dispatch. The caller still proves the original source/control and gate.
    func sendNameHeld(at source: AXMixerStripBinding.Binding) -> Bool {
        guard hasMatchingNameGoals else { return true }
        guard let task = sendTask, changedNameGoals.count == 1,
              let goal = changedNameGoals.first, goal.reference == task.reference,
              let effect = nameExecutions[goal.reference]?.inverse.flatMap(ExactTrackNameAdapter.recordedNameEffect),
              // An actual Input renewal can retire the captured strip. Match
              // the owned effect at this exact source and the original header.
              effect.matches(.init(track: task.pair.track, strip: source)),
              effect.trackName.utf8.elementsEqual(goal.name.utf8),
              task.pair.track.currentIndex() != nil,
              case .success(let name?) = AXValueExtractors.extractTrackNameResult(
                from: task.pair.track.header, runtime: task.pair.track.runtime.ax),
              name.utf8.elementsEqual(effect.trackName.utf8),
              case .success(let stripName?) = AXPluginInstanceIdentity.stripNameResult(
                source.strip, runtime: task.pair.track.runtime.ax),
              stripName.utf8.elementsEqual(effect.stripName.utf8) else { return false }
        return task.pair.track.currentIndex() != nil
            && source.currentIndex(runtime: task.pair.track.runtime) != nil
    }

    private var changedNameGoals: [NameGoal] {
        guard renameCapture != nil else { return [] }
        return nameGoals.filter { !$0.before.utf8.elementsEqual($0.name.utf8) }
    }

    private var ownedNameEffects: [ExactTrackNameAdapter.OwnedInverse] {
        nameExecutions.values.compactMap(\.inverse)
    }

    private func originalSelectionHeld() -> Bool {
        guard let origin = selectionOrigin else { return true }
        if let batch = ExactTrackNameAdapter.orderedBatch { return batch.exclusive(origin) }
        guard let index = ExactTrackNameAdapter.nameIndex(origin),
              AccessibilityChannel.selectionIsExclusive(index: index, runtime: origin.runtime) else { return false }
        return ExactTrackNameAdapter.nameIndex(origin) == index
    }

    /// The same, for a check that comes right after a name was written: Logic redraws the row it gives the selection
    /// back to. One look at the wrong moment undid 61 finished steps of 64 (12-31, 60 tracks). Reads only.
    static func originalSelectionSettles(_ held: () -> Bool) async -> Bool {
        for _ in 0..<12 {
            if held() { return true }
            guard ExactTrackNameAdapter.operationPermitted(),
                  (try? await Task.sleep(for: .milliseconds(50))) != nil else { return false }
        }
        return held()
    }

    private func nameAction(_ goal: NameGoal) -> ExactTrackNameAdapter.Action {
        .init(projectReference: projectRef, targetReference: goal.reference,
            expectedBefore: goal.before, desiredAfter: goal.name)
    }

    private func projectIsCurrent(allowPendingCancellation: Bool = false) async -> Bool {
        guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
        if !allowPendingCancellation, await journal.record(for: plan.idempotencyKey) == .cancellationRequested {
            return false
        }
        if sortTask != nil, !(await sortRegistryHeld()) { return false }
        guard let target = await registry.resolve(allocationProject ?? restoredProject ?? sortProject ?? projectRef), target.kind == .project,
              target.projectEpoch == registryProjectEpoch,
              let url = URL(string: document), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              target.descriptor.projectFilePath?.utf8.elementsEqual(url.path.utf8) == true,
              await cache.getProject().filePath?.utf8.elementsEqual(url.path.utf8) == true,
              await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
              (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
        return true
    }

    private func navigation(runtime: AXLogicProElements.Runtime, allowPendingCancellation: Bool = false) async -> AccessibilityChannel.OwnedMixerObservationNavigation? {
        let sortedRows: [TrackState]?
        if sortTask != nil {
            guard let read = sortReading(), read.order == currentSortOrder else { return nil }
            // Only the owned sort's independently verified whole footprint
            // permits the new physical order/selection, not a fresh baseline.
            sortedRows = read.rows
        } else { sortedRows = nil }
        guard let binding = mixerTask?.binding,
              await projectIsCurrent(allowPendingCancellation: allowPendingCancellation), let pid = binding.pid, runtime.logicProPID() == pid,
              let app = binding.app, let currentApp = AXLogicProElements.appRoot(runtime: runtime), CFEqual(app, currentApp),
              let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: runtime.ax),
              let originalFocus = transferredFocus ?? binding.focus, CFEqual(focus, originalFocus),
              let target = await registry.resolve(sortProject ?? projectRef),
              let original = binding.navigationBaseline,
              let navigation = AccessibilityChannel.OwnedMixerObservationNavigation(window: binding.window, runtime: runtime,
                expectedProject: target.descriptor, requiresProjectReference: true,
                referenceIsCurrent: { [self] in await projectIsCurrent(allowPendingCancellation: allowPendingCancellation) }),
              navigation.title.utf8.elementsEqual(binding.title.utf8), navigation.document.utf8.elementsEqual(binding.document.utf8),
              navigation.headers.count == original.headers.count,
              zip(navigation.headers, sortedRows?.compactMap { $0.physicalBinding?.header } ?? original.headers)
                .allSatisfy({ CFEqual($0, $1) }),
              navigation.selected == (sortedRows?.compactMap(\.selectionReadback) ?? original.selected),
              await projectIsCurrent(allowPendingCancellation: allowPendingCancellation) else { return nil }
        return navigation
    }

    private func stop(runtime: AXLogicProElements.Runtime) -> Bool {
        guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
              let app = mixerTask?.binding.app,
              let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String,
                  runtime: runtime.ax) else { return true }
        // Each census check still reads and classifies fresh focus. The outer
        // navigation boundaries independently revalidate the retained app/PID.
        return StatePoller.backgroundTickYields(to: AccessibilityChannel.readLogicKeyboardFocus(of: focus, runtime: runtime))
    }

    /// Sort's old reference strings annotate the observed permutation only.
    /// They never become mutation authority after the scalar invalidates topology.
    private static func sortOrderValue(_ order: [String]) -> Value? {
        // Existing inverse ownership accepts exact scalars, not arrays. This
        // JSON string is an annotation of an actual read, never a binding token.
        guard let json = try? encodeJSONStrict(Value.array(order.map(Value.string)), compact: true) else { return nil }
        return .string(json)
    }

    private func sortReading(verifiedOrder: [String]? = nil) -> (rows: [TrackState], order: [String])? {
        guard let sort = sortTask, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
        let binding = sort.binding, runtime = binding.runtime
        func scopeHeld() -> Bool {
            guard runtime.logicProPID() == binding.pid, runtime.focusedApplicationPID() == binding.pid,
                  let app = AXLogicProElements.appRoot(runtime: runtime), binding.app.map({ CFEqual($0, app) }) == true,
                  let window = AXLogicProElements.mainWindow(runtime: runtime), CFEqual(window, binding.window),
                  AXHelpers.getTitle(window, runtime: runtime.ax)?.utf8.elementsEqual(binding.title.utf8) == true,
                  case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime)
            else { return false }
            return document.utf8.elementsEqual(binding.document.utf8)
        }
        // Positive contradictions are recorded before refusing, so the dispatcher
        // retires the affected references even though this reading fails.
        func recordContradictions(headers: [AXUIElement], rows: [TrackState]?) -> Bool {
            guard let sink = AXTrackBinding.contradictions else { return true }
            for original in sort.rows.compactMap(\.physicalBinding)
            where !headers.contains(where: { CFEqual($0, original.header) }) {
                sink.record(window: original.window, header: original.header, document: original.document)
            }
            for row in rows ?? [] where row.isStackHeader == true {
                if let physical = row.physicalBinding {
                    sink.record(window: physical.window, header: physical.header, document: physical.document)
                }
            }
            return true
        }
        guard scopeHeld(), case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: binding.window, runtime: runtime),
              recordContradictions(headers: headers, rows: nil),
              headers.count == sort.rows.count,
              headers.allSatisfy({ header in headers.filter { CFEqual($0, header) }.count == 1 }),
              (AXLogicProElements.hiddenTrackViewRead(headers: headers, in: binding.window, runtime: runtime)?.shown == true
                || renameCapture?.freshPopulation?.audioOrder == true),
              let rawRows = AccessibilityChannel.readTrackStates(from: headers, in: binding.window,
                runtime: runtime, readingTypeHelp: false,
                stoppingWhen: { (try? SessionPopulationObservation.requireOwnedAcquisition()) == nil }).states,
              recordContradictions(headers: headers, rows: rawRows),
              let rows = AccessibilityChannel.soloPresentationSafeTrackStates(rawRows),
              rows.count == sort.rows.count,
              rows.allSatisfy({ $0.isStackHeader == false && $0.physicalBinding != nil }),
              Set(rows.map(\.name)).count == rows.count,
              let transport = try? AXLogicProElements.observedTransportActivity(in: binding.window, runtime: runtime,
                checking: { try SessionPopulationObservation.requireOwnedAcquisition() }),
              !transport.isPlaying, !transport.isRecording,
              let originalTransport = binding.transport,
              CFEqual(transport.controlBar, originalTransport.controlBar), CFEqual(transport.play, originalTransport.play),
              CFEqual(transport.record, originalTransport.record),
              case .locale(let locale) = AXLogicProElements.logicUILocaleIdentifierRead(runtime: runtime),
              locale == binding.uiLocale else { return nil }
        // The sort leaf independently verified the complete order. LB-227:
        // a later read may already see new elements. Before the inverse, only
        // accept replacements the whole layout read has just identified.
        let held = sort.rows.allSatisfy { row in
            row.physicalBinding.map { original in headers.contains { CFEqual($0, original.header) } } == true
        }
        let expectedOrder = verifiedOrder ?? sortLeafOrder ?? currentSortOrder
        if !held {
            guard renameCapture != nil, orderedBatch != nil else { return nil }
            if verifiedOrder == nil {
                guard sortApplied, let expected = expectedOrder,
                      headers.elementsEqual(expected, by: { header, ref in
                          renewedHeaders[ref].map { CFEqual(header, $0) } == true
                      }) else { return nil }
            }
        }
        func footprint(_ row: TrackState) -> Data? {
            guard let data = try? JSONEncoder().encode(row),
                  var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            object.removeValue(forKey: "id")
            return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        var order: [String] = []
        for row in rows {
            let matches = sort.rows.indices.filter { sort.rows[$0].name.utf8.elementsEqual(row.name.utf8) }
            guard matches.count == 1, let index = matches.first,
                  let before = footprint(sort.rows[index]), let after = footprint(row), before == after else { return nil }
            order.append(sort.before[index])
        }
        guard scopeHeld(), (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return nil }
        guard held || order == expectedOrder else { return nil }
        return (rows, order)
    }

    private func sortRegistryHeld() async -> Bool {
        guard let sort = sortTask, await registry.currentSnapshot == (sortSnapshot ?? sort.snapshot),
              await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
              let project = await registry.resolveCurrentProject(sortProject ?? projectRef),
              let url = URL(string: document), url.isFileURL,
              project.descriptor.projectFilePath?.utf8.elementsEqual(url.path.utf8) == true,
              await cache.getProject().filePath?.utf8.elementsEqual(url.path.utf8) == true else { return false }
        return true
    }

    private var currentSortOrder: [String]? {
        guard let sort = sortTask, !sortAttempted || sortApplied else { return nil }
        return sortApplied && !sortInverseConsumed ? sort.policy.expectedOrder : sort.before
    }

    private func sortFootprintHeld() -> Bool {
        guard let expected = currentSortOrder else { return false }
        return sortReading()?.order == expected
    }

    /// The existing sort calls this immediately before its actual measured menu leaf.
    /// It is inert for scalar callers and cannot authorize another sort/plan.
    func permitsSortLeaf() -> Bool {
        guard let expected = sortLeafOrder else { return false }
        return sortReading()?.order == expected
    }

    private func readSortState(_ step: SagaStep) async -> ObservedState? {
            guard supports(step), !sortAttempted || sortApplied, await sortRegistryHeld(),
                  let reading = sortReading(), await sortRegistryHeld() else { return nil }
            guard let value = Self.sortOrderValue(reading.order) else { return nil }
            let evidence = SagaReadEvidence(readSource: .axTrackOrder, provenance: .liveIndependent,
                trackIndex: nil, projectReference: (sortProject ?? projectRef).rawValue, field: "track_order_json",
                observed: value, sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
            return .init(read: evidence)
    }

    func performSort(_ step: SagaStep, router: ChannelRouter) async -> CallTool.Result {
        let restoring = sortAttempted
            guard let sort = sortTask, supports(step), await sortRegistryHeld(),
                  (!restoring || (sortApplied && !sortInverseConsumed)),
                  let before = sortReading(), before.order == (restoring ? sort.policy.expectedOrder : sort.before),
                  step.params["expected_order"] == Self.sortOrderValue(restoring ? sort.before : sort.policy.expectedOrder),
                  await sortRegistryHeld() else { return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false]) }
            let snapshot = await registry.currentSnapshot
            let project = ProjectInfo(name: AccessibilityChannel.projectName(fromWindowTitle: sort.binding.title),
                filePath: URL(string: document)?.path)
            guard case .issued(let currentProject) = await ProjectReferenceIssuance.issue(cached: project, registry: registry, snapshot: snapshot),
                  let issued = await TrackReferenceIssuance.issue(for: before.rows, registry: registry, snapshot: snapshot) else {
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
            let desired = restoring ? sort.before : sort.policy.expectedOrder
            var freshReferences: [String] = []
            for reference in desired {
                guard let index = before.order.firstIndex(of: reference), let current = issued.byRow[index] else {
                    return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
                }
                freshReferences.append(current.rawValue)
            }
            guard await registry.currentSnapshot == snapshot, await sortRegistryHeld() else {
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
            if restoring { sortInverseConsumed = true }
            sortLeafOrder = before.order
            sortLeafHeaders = before.rows.compactMap { $0.physicalBinding?.header }
            defer { sortLeafOrder = nil; sortLeafHeaders = nil }
            let result = await AXHelpers.HelpReadGuard.$current.withValue(
                .init(allowHelpReads: false, stop: { (try? SessionPopulationObservation.requireOwnedAcquisition()) == nil })) {
                await ApprovedSessionRepair.$current.withValue(self) {
                    await TrackDispatcher.handle(command: "sort_verified", params: [
                        "criterion": .string((restoring ? sort.policy.inverseCriterion : sort.policy.criterion).rawValue),
                        "expected_order": .array(freshReferences.map(Value.string)), "confirmed": .bool(true)],
                        router: router, cache: cache, targetRegistry: registry)
                }
            }
            let text: String
            if case .text(let value, _, _) = result.content.first { text = value } else { text = "" }
            let body = decodedJSONObject(text)
            let attempted = body?["write_attempted"] as? Bool == true
            guard attempted else { return result }
            sortAttempted = true
            let afterSnapshot = await registry.currentSnapshot
            guard afterSnapshot.projectEpoch == snapshot.projectEpoch,
                  afterSnapshot.topologyGeneration == snapshot.topologyGeneration + 1,
                  body?["state"] as? String == "A", let after = sortReading(verifiedOrder: desired), after.order == desired,
                  case .issued(let renewedProject) = await ProjectReferenceIssuance.issue(cached: project,
                    registry: registry, snapshot: afterSnapshot),
                  await TrackReferenceIssuance.issue(for: after.rows, registry: registry, snapshot: afterSnapshot) != nil,
                  await registry.currentSnapshot == afterSnapshot else {
                sortApplied = false
                return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable,
                    extras: ["write_attempted": true]), isError: true)
            }
            if renameCapture != nil {
                var renewed: [String: AXUIElement] = [:]
                for (ref, row) in zip(after.order, after.rows) { renewed[ref] = row.physicalBinding?.header }
                guard renewed.count == desired.count else {
                    return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable,
                        extras: ["write_attempted": true]), isError: true)
                }
                renewedHeaders = renewed
            }
            sortSnapshot = afterSnapshot; sortProject = renewedProject; sortApplied = true
            _ = currentProject
            return result
    }

    private func reading() async -> (Bool, AXUIElement?)? {
        guard let binding = mixerTask?.binding else { return nil }
        let runtime = binding.runtime
        // Pending journal cancellation must not suppress the independent reads
        // needed to verify a forward effect or conditionally restore our own one.
        guard let navigation = await navigation(runtime: runtime, allowPendingCancellation: true) else { return nil }
        if let task = mixerTask, task.before != task.desired,
           !navigation.hasQualifiedFinalVisibilityFocus() { return nil }
        let observed = await navigation.approvedVisibility(expectedTransport: binding.transport,
            stoppingWhen: { [self] in stop(runtime: runtime) })
        if sortTask != nil {
            guard sortFootprintHeld(), await sortRegistryHeld() else { return nil }
        }
        return observed
    }

    private var layoutChanged = false
    private var layoutSnapshot: TargetRegistrySnapshot?
    private var verifiedLayoutSnapshot: TargetRegistrySnapshot?

    // A verified stack deliberately retires the old references. Only the
    // journal's own continuation can still prove the captured physical rows.
    func renewedLayoutTargets(for proposed: SagaPlan) async -> Set<TargetReference> {
        guard layoutChanged, proposed == plan, let snapshot = layoutSnapshot,
              await registry.currentSnapshot == snapshot,
              verifiedLayoutSnapshot == snapshot, let capture = renameCapture else { return [] }
        var targets = Set(capture.tracks.compactMap { capture.issued?.byTrackIndex[$0.id] })
        targets.insert(projectRef)
        return targets
    }
    // The deadline can win while a synchronous native read is still in progress.
    private let stepLock = NSLock()
    private var currentStep = 0

    func noteStep(_ index: Int) {
        stepLock.withLock { currentStep = index }
    }

    func includingStop(_ result: SagaJournal.StoredOutcome) -> SagaJournal.StoredOutcome {
        guard var body = decodedJSONObject(result.body), body["run"] as? String == "stopped",
              body["stop_reason"] == nil else { return result }
        let issue = (body["issues"] as? [[String: Any]])?.first
        let index = issue?["step_index"] as? Int ?? stepLock.withLock { currentStep }
        let reason = issue?["reason"] as? String ?? issue?["code"] as? String
            ?? body["goal_verification_failure"] as? String ?? body["error"] as? String ?? "preflight_failed"
        SagaWire.describeStop(&body, plan: plan, index: index, reason: reason)
        return .init(body: HonestContract.jsonString(body), isError: result.isError, auxReceipt: result.auxReceipt)
    }

    // The first step already reads its own prerequisites before writing. A later
    // summing stack or Aux must be able to read All before any earlier edit.
    static func mixerPrerequisite(_ steps: [SagaStep], creatingAux: Bool) -> Int? {
        steps.indices.dropFirst().first { index in
            let step = steps[index]
            return (step.operationID == .tracksStack && step.params["kind"] == .string("summing"))
                || (creatingAux && step.operationID == .mixerSetOutputVerified)
        }
    }

    /// Which reading of the Mixer failed, for the answer.
    private(set) var mixerPrerequisiteCheck = "project_unread"

    func unreadMixerPrerequisite() async -> Int? {
        guard let index = Self.mixerPrerequisite(plan.steps, creatingAux: outputTask?.creationBus != nil)
        else { return nil }
        noteStep(index)
        defer { noteStep(0) }
        let stack = plan.steps[index].operationID == .tracksStack
        let binding = stack ? renameCapture?.tracks.first?.physicalBinding : outputTask?.pair.track
        guard let binding, await projectIsCurrent(),
              AccessibilityChannel.document(of: binding.window, runtime: binding.runtime) == document else { return index }
        var restoration = AccessibilityChannel.StackRestoration()
        defer { recordMixerScroll(restoration.scrollEffects) }
        guard let drawing = await AccessibilityChannel.stackDrawing(binding.runtime, owner: binding.window,
                  restoration: &restoration, stackRead: stack) else {
            mixerPrerequisiteCheck = "mixer_unread strips=\(restoration.unreadStrips.count) " + restoration.refusedChecks
            return index
        }
        guard restoration.restored else { mixerPrerequisiteCheck = restoration.refusedChecks; return index }
        recordUnverifiedMixer(drawing.routes)
        // Resolve every later stack against the names held before the first rename.
        for i in plan.steps.indices {
            let step = plan.steps[i]
            if step.operationID == .tracksStack, step.params["kind"] == .string("summing") {
                guard let capture = renameCapture, let issued = capture.issued,
                      let members = step.params["members"]?.arrayValue else { return i }
                let names = members.compactMap { member -> String? in
                    guard let ref = member.stringValue else { return nil }
                    return capture.tracks.first { issued.byTrackIndex[$0.id]?.rawValue == ref }?.name
                }
                guard names.count == members.count,
                      AccessibilityChannel.commonStackOutput(names: names, routes: drawing.routes) != nil else {
                    mixerPrerequisiteCheck = "member_output"
                    return i
                }
            } else if step.operationID == .mixerSetOutputVerified, let task = outputTask, let bus = task.creationBus {
                guard let source = drawing.elements.firstIndex(where: { CFEqual($0, task.pair.strip.strip) }),
                      AuxBus.allocationReadable(drawing.routes, source: source),
                      drawing.routes[source].outputAssignment == task.before,
                      !drawing.routes.contains(where: { $0.inputBus == bus || $0.feeds(bus) }) else {
                    mixerPrerequisiteCheck = "aux_source_or_bus"
                    return i
                }
            }
        }
        guard await projectIsCurrent(),
              AccessibilityChannel.document(of: binding.window, runtime: binding.runtime) == document else {
            mixerPrerequisiteCheck = "project_changed"
            return index
        }
        // Names, order and routes may change in this plan. The step reads again.
        return nil
    }

    private var verifiedMixer: AuxBus.Drawing?
    private var createdStacks = Set<String>()
    private var originalStacks: [SavedTrackRail.Row]?
    private var originalKinds: [TrackStackKind?]?
    private var beforeGather: [TargetReference: [String]] = [:]
    /// The whole list as the final layout check read it, with the rows of closed stacks.
    private var finalStructure: TrackStackStructure?
    private var folderReceipts: [TargetReference: UUID] = [:]

    private struct LayoutRead {
        let surface: AXTrackStackSurface
        let structure: TrackStackStructure
        let order: [String]
        let entries: [String: Int]
        let groups: [String: TrackStackNode]
    }

    private func expectedName(_ row: TrackState, _ ref: TargetReference) -> String {
        nameGoals.first(where: { $0.reference == ref })?.name ?? row.name
    }

    private func readLayout(renewing: Bool = false, onRefusal: (String) -> Void = { _ in }) -> LayoutRead? {
        func unread(_ code: String, _ why: String) -> LayoutRead? {
            onRefusal(code)
            Log.info("Layout not read: \(why)", subsystem: "saga")
            return nil
        }
        guard let capture = renameCapture, let issued = capture.issued,
              let first = capture.tracks.first?.physicalBinding,
              ExactTrackNameAdapter.operationPermitted() else { return unread("layout_operation", "operation ended") }
        let surface = AXTrackStackSurface(runtime: first.runtime, project: (first.window, document))
        let live: TrackStackStructure
        switch TrackStackEngine.readStructure(surface, refreshingHeaders: renewing) {
        case .success(let structure): live = structure
        case .failure(let failure): return unread("layout_structure", "structure \(failure)")
        }
        func held(_ row: TrackState) -> AXUIElement? {
            issued.byTrackIndex[row.id].flatMap { renewedHeaders[$0.rawValue] } ?? row.physicalBinding?.header
        }
        // After a sort or a stack Logic draws rows anew, some of them later than the command's own check, and an element
        // that was held for one track can then stand for another one (13.0.1, LB-227). So an element counts only while it
        // shows its track's approved name; otherwise the row is the one track with the row's name. The caller compares
        // the order of the whole list.
        let names = capture.tracks.map { row in issued.byTrackIndex[row.id].map { expectedName(row, $0) } ?? row.name }
        let expectedOrder = sortedOrder ?? capture.tracks.compactMap { issued.byTrackIndex[$0.id]?.rawValue }
        func track(of row: TrackStackRow, header: AXUIElement, at offset: Int) -> Int? {
            let same = names.indices.filter { names[$0].utf8.elementsEqual(row.name.utf8) }
            if layoutChanged, same.count > 1 {
                guard expectedOrder.indices.contains(offset) else { return nil }
                return same.first { issued.byTrackIndex[capture.tracks[$0].id]?.rawValue == expectedOrder[offset] }
            }
            let element = capture.tracks.firstIndex { held($0).map { CFEqual($0, header) } == true }
            if renewing && !layoutChanged, let element { return element }
            guard layoutChanged || renewing, element.map({ !same.contains($0) }) ?? true else { return element }
            return same.count == 1 ? same[0] : nil
        }
        var order: [String] = [], entries: [String: Int] = [:], groups: [String: TrackStackNode] = [:]
        // Preserve the original subtrees, including children that had no visible reference.
        let oldHeaders = Set(capture.tracks.filter { $0.isStackHeader == true }.map(\.name))
        var old: [SavedTrackRail.Row] = []
        var oldParent = false, oldPositions = Set<Int>()
        for (position, entry) in live.entries.enumerated() {
            if entry.depth == 0 { oldParent = entry.row.isStackHeader == true && oldHeaders.contains(entry.row.name) }
            if oldParent {
                oldPositions.insert(position)
                old.append(.init(name: entry.row.name, isStackHeader: entry.row.isStackHeader,
                                 collapsed: entry.row.collapsed, depth: entry.depth))
                if entry.visibleIndex == nil { continue }
            } else if entry.row.isStackHeader == true { continue }
            guard let binding = entry.row.binding, binding.document == document, CFEqual(binding.window, first.window),
                  let i = track(of: entry.row, header: binding.header, at: order.count), let ref = issued.byTrackIndex[capture.tracks[i].id], entries[ref.rawValue] == nil,
                  entry.row.isStackHeader == capture.tracks[i].isStackHeader else { return unread("layout_header", "row \(position) is none of the held rows") }
            guard entry.row.name.utf8.elementsEqual(expectedName(capture.tracks[i], ref).utf8) else {
                return unread("layout_name", "row \(position) has another name")
            }
            entries[ref.rawValue] = position
            order.append(ref.rawValue)
            if layoutChanged || renewing { renewedHeaders[ref.rawValue] = binding.header }
        }
        guard order.count == capture.tracks.count else { return unread("layout_count", "rows \(order.count) of \(capture.tracks.count)") }
        let kinds = live.stacks.filter { oldPositions.contains($0.position) }.map(\.kind)
        guard originalStacks == nil || (originalStacks == old && originalKinds == kinds) else {
            return unread("existing_stack", "existing stack changed")
        }
        for node in live.stacks where !oldPositions.contains(node.position) {
            guard let goal = layoutSteps.first(where: { step in
                guard step.operationID == .tracksStack, let refs = step.params["members"]?.arrayValue else { return false }
                if let name = step.params["name"]?.stringValue, !node.header.utf8.elementsEqual(name.utf8) { return false }
                return refs.compactMap { $0.stringValue.flatMap { entries[$0] } } == node.members
                    && refs.count == node.members.count && step.params["kind"]?.stringValue == node.kind?.rawValue
            }), let key = goal.targetRef?.rawValue, groups[key] == nil else {
                return unread("unexpected_stack", "a stack of \(node.members.count) with kind \(node.kind?.rawValue ?? "unread") is not in the plan")
            }
            groups[key] = node
        }
        if originalStacks == nil { originalStacks = old; originalKinds = kinds }
        return LayoutRead(surface: surface, structure: live, order: order, entries: entries, groups: groups)
    }

    private func layoutObservation(_ step: SagaStep, order: [String], groups: [String: TrackStackNode]) -> ObservedState {
        let sorting = step.operationID == .tracksSortVerified || step.params["via"] == .string("temporary_folder")
        let value: Value = sorting ? (Self.sortOrderValue(order) ?? .null) : .bool(groups[step.targetRef?.rawValue ?? ""] != nil)
        let read = SagaReadEvidence(readSource: .axTrackOrder, provenance: .liveIndependent, trackIndex: nil,
            projectReference: projectRef.rawValue, field: step.expectedInverse.valueParameter, observed: value,
            sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
        return .init(value: value, evidence: read.summary, read: read)
    }

    func performLayout(_ step: SagaStep, router: ChannelRouter) async -> CallTool.Result {
        func refuse() -> CallTool.Result {
            toolStateCResult(.staleTargetReference, hint: "The original layout or an owned inverse could not be proven.",
                             extras: ["write_attempted": false])
        }
        guard supports(step), let ref = step.targetRef, let capture = renameCapture,
              await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
              await registry.currentProjectEpoch == registryProjectEpoch,
              let current = readLayout(), Set(current.groups.keys) == createdStacks, ExactTrackNameAdapter.operationPermitted() else { return refuse() }
        if let layoutSnapshot, await registry.currentSnapshot != layoutSnapshot { return refuse() }
        let forward = plan.steps.contains(step)
        verifiedLayoutSnapshot = nil
        let original = capture.tracks.compactMap { capture.issued?.byTrackIndex[$0.id]?.rawValue }
        if step.operationID == .tracksSortVerified {
            guard current.groups.isEmpty else { return refuse() }
            if forward {
                guard !layoutChanged, current.order == original,
                      let fresh = capture.freshPopulation, fresh.audioOrder,
                      let binding = fresh.presentationBinding, let snapshot = capture.targetSnapshot,
                      let text = step.params["expected_order"]?.stringValue,
                      let desired = try? JSONDecoder().decode([String].self, from: Data(text.utf8)),
                      desired.count == original.count, Set(desired) == Set(original),
                      let rows = AccessibilityChannel.readTrackStates(from: current.structure.entries.compactMap { $0.row.binding?.header },
                        in: binding.window, runtime: binding.runtime, readingTypeHelp: false,
                        stoppingWhen: { !ExactTrackNameAdapter.operationPermitted() }).states,
                      let baseline = AccessibilityChannel.soloPresentationSafeTrackStates(rows),
                      baseline.map(\.name) == current.structure.entries.map(\.row.name) else { return refuse() }
                sortTask = SortTask(policy: .init(criterion: .trackName, expectedOrder: desired, inverseCriterion: .audioChannel),
                                    before: original, rows: baseline, binding: binding, snapshot: snapshot)
            } else {
                guard sortApplied, current.order == sortedOrder else { return refuse() }
            }
            let result = await performSort(step, router: router)
            layoutChanged = sortAttempted
            layoutSnapshot = await registry.currentSnapshot
            if !forward, toolResultIsVerified(result) { await layoutReturned(router) }
            return result
        }
        let order = sortedOrder ?? original
        guard current.order == order else { return refuse() }
        let result: ChannelResult
        if step.params["via"] == .string("temporary_folder") {
            guard current.groups.isEmpty, Self.sortOrderValue(order) == step.params[forward ? "before" : "after"],
                  step.params["grouped"] == step.params[forward ? "after" : "before"],
                  let text = step.params["grouped"]?.stringValue,
                  let desired = try? JSONDecoder().decode([String].self, from: Data(text.utf8)),
                  let owner = current.surface.project?.owner,
                  let watch = AccessibilityChannel.PanelWatch(owner: owner, runtime: current.surface.runtime, kind: .stack)
            else { return refuse() }
            var surface = current.surface
            surface.watch = watch
            let indices = desired.compactMap { order.firstIndex(of: $0) }
            result = TrackStackEngine.move(surface, from: current.structure.entries.filter { $0.visibleIndex != nil }.map(\.row),
                                           to: indices, preservingStacks: true)
            if let strips = decodedJSONObject(result.message)?["leftover_strips"] as? [String] {
                leftoverStrips.append(contentsOf: strips)
            }
            if channelResultIsVerified(result) { movedOrder = desired }
        } else if forward {
            guard current.groups[ref.rawValue] == nil, let members = step.params["members"]?.arrayValue,
                  let kind = step.params["kind"]?.stringValue else { return refuse() }
            let refs = members.compactMap(\.stringValue)
            guard refs.first == ref.rawValue, order.filter(refs.contains) == refs,
                  refs.allSatisfy({ key in
                      guard let position = current.entries[key] else { return false }
                      let entry = current.structure.entries[position]
                      return entry.parent == nil && entry.row.isStackHeader == false
                  }) else { return refuse() }
            let entries = current.structure.entries
            let indices = members.compactMap { $0.stringValue.flatMap { current.entries[$0] } }.compactMap { entries[$0].visibleIndex }
            guard indices.count == members.count, let runtime = capture.tracks.first?.physicalBinding?.runtime else { return refuse() }
            let previous = verifiedMixer
            if kind == "summing" { verifiedMixer = nil }
            var params = ["action": "create", "kind": kind, "indices": indices.map(String.init).joined(separator: ",")]
            params["name"] = step.params["name"]?.stringValue
            result = await AccessibilityChannel.trackStack(params: params, runtime: runtime, rename: { index, name in
                let selection = await ControlSelection.$selectingForRename.withValue(true) {
                    await router.route(operation: "track.select", params: ["index": String(index)])
                }
                guard channelResultIsVerified(selection) else { return false }
                return await ControlSelection.$pressedTrack.withValue(index) {
                    channelResultIsVerified(await router.route(operation: "track.rename", params: ["index": String(index), "name": name]))
                }
            },
                approvedRows: entries.filter { $0.visibleIndex != nil }.map(\.row), priorMixer: previous,
                reportScroll: recordMixerScroll,
                verifiedMixer: { [self] drawing in self.verifiedMixer = drawing })
            if kind == "summing", verifiedMixer == nil {
                if decodedJSONObject(result.message)?["write_attempted"] as? Bool == false {
                    verifiedMixer = previous
                    return toolTextResultTreatingUnverifiedAsError(result)
                }
                await registry.bumpTopologyGeneration()
                return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable,
                    extras: ["write_attempted": true, "track_routes_verified": false,
                             "observed": result.message]), isError: true)
            }
            if channelResultIsVerified(result) {
                beforeGather[ref] = order
                movedOrder = TrackStackEngine.gathered(order, pass: refs)
                createdStacks.insert(ref.rawValue)
            }
            if channelResultIsVerified(result), let raw = decodedJSONObject(result.message)?["folder_receipt"] as? String {
                folderReceipts[ref] = UUID(uuidString: raw)
            }
        } else {
            guard let receipt = folderReceipts[ref], let node = current.groups[ref.rawValue],
                  let index = current.structure.entries[node.position].visibleIndex else { return refuse() }
            guard let owner = current.surface.project?.owner,
                  let watch = AccessibilityChannel.PanelWatch(owner: owner, runtime: current.surface.runtime, kind: .stack)
            else { return refuse() }
            var surface = current.surface
            surface.watch = watch
            result = TrackStackEngine.flatten(surface, index: index, compensating: receipt)
            if channelResultIsVerified(result) {
                movedOrder = beforeGather.removeValue(forKey: ref)
                createdStacks.remove(ref.rawValue)
            }
        }
        if step.params["kind"] != .string("summing") {
            unverifiedStrips += decodedJSONObject(result.message)?["unverified_strips"] as? [String] ?? []
        }
        if channelResultIsVerified(result) || decodedJSONObject(result.message)?["write_attempted"] as? Bool == true {
            layoutChanged = true
            await registry.bumpTopologyGeneration()
            layoutSnapshot = await registry.currentSnapshot
            if !forward, createdStacks.isEmpty, let sort = sortTask, let snapshot = layoutSnapshot,
               let rows = sortReading(), rows.order == sort.policy.expectedOrder,
               case .issued(let project) = await ProjectReferenceIssuance.issue(cached: await cache.getProject(),
                    registry: registry, snapshot: snapshot) {
                sortSnapshot = snapshot
                sortProject = project
            }
            if !forward, channelResultIsVerified(result) { await layoutReturned(router) }
        }
        return toolTextResultTreatingUnverifiedAsError(result)
    }

    private struct RestoredName {
        let index: Int
        let track: TargetReference
        let strip: TargetReference
    }
    private var restoredNames: [TargetReference: RestoredName] = [:]
    private var namesLost: String?
    private var inspectedLayout = false
    private var compensationChecks: [Int: String] = [:]

    private func loseNames(_ check: String) {
        if namesLost == nil { namesLost = check }
        Log.info("Name batch lost: \(check)", subsystem: "ax")
    }

    private func recordCheck(_ step: SagaStep, _ check: String) {
        guard let index = plan.steps.firstIndex(where: {
            $0.operationID == step.operationID && $0.targetRef == step.targetRef &&
                $0.expectedInverse == step.expectedInverse
        }) else { return }
        compensationChecks[index] = check.lowercased().replacingOccurrences(of: " ", with: "_")
    }

    private func layoutReturned(_ router: ChannelRouter) async {
        guard createdStacks.isEmpty, !sortAttempted || sortInverseConsumed,
              let capture = renameCapture, let issued = capture.issued else { return }
        let original = capture.tracks.compactMap { issued.byTrackIndex[$0.id]?.rawValue }
        guard sortedOrder == nil || sortedOrder == original else { return }
        await renewColorTargets(router)
        guard !ownedNameEffects.isEmpty else { return }
        await renewBatch(capture, issued: issued, original: original)
    }

    // The layout reader itself presses and restores disclosures. On the first
    // inverse after a refusal, renew only a changed census, without selecting.
    private func recoverInspectedLayout(_ batch: ExactTrackNameAdapter.OrderedBatch) async {
        inspectedLayout = false
        var redraw = batch.redrawCheck()
        if redraw == nil, let origin = selectionOrigin, !batch.exclusive(origin) {
            guard !(await Self.originalSelectionSettles({ batch.exclusive(origin) })) else { return }
            redraw = batch.redrawCheck()
            if redraw == nil { return loseNames("origin_selection") }
        }
        guard let check = redraw else { return }
        Log.info("Layout inspection invalidated \(check)", subsystem: "ax")
        guard let capture = renameCapture, let issued = capture.issued,
              let snapshot = capture.targetSnapshot, await registry.currentSnapshot == snapshot,
              await projectIsCurrent(allowPendingCancellation: true) else { return loseNames("capture_snapshot") }
        layoutSnapshot = snapshot
        await renewBatch(capture, issued: issued, original: capture.tracks.compactMap { issued.byTrackIndex[$0.id]?.rawValue })
    }

    private func renewBatch(_ capture: SessionPopulationObservation.Capture, issued: IssuedTrackReferences,
                            original: [String]) async {
        func refuse(_ check: String) { loseNames(check) }
        guard let batch = orderedBatch else { return refuse("ordered_batch") }
        guard let originIndex = capture.tracks.firstIndex(where: { $0.selectionReadback == true }) else {
            return refuse("selection_origin")
        }
        guard let snapshot = layoutSnapshot, await registry.currentSnapshot == snapshot else { return refuse("snapshot") }
        guard snapshot.projectEpoch == registryProjectEpoch, await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
              let path = capture.project.filePath,
              await cache.getProject().filePath?.utf8.elementsEqual(path.utf8) == true else { return refuse("project") }
        guard let live = readLayout(renewing: true, onRefusal: refuse) else { return }
        guard live.groups.isEmpty, live.order == original else { return refuse("original_order_or_groups") }
        let headers = live.order.compactMap { renewedHeaders[$0] }
        var written: [Int: (track: String, strip: String)] = [:]
        for goal in changedNameGoals {
            guard let i = live.order.firstIndex(of: goal.reference.rawValue),
                  let proof = nameExecutions[goal.reference]?.inverse,
                  let effect = ExactTrackNameAdapter.recordedNameEffect(proof),
                  effect.trackName.utf8.elementsEqual(goal.name.utf8), effect.matches(batch.pairs[i])
            else { return refuse("original name receipt") }
            written[i] = (effect.trackName, effect.stripName)
        }
        guard let current = batch.renewed(capture, restoredHeaders: headers, written: written,
                                          onRefusal: refuse) else { return }
        let origin = current.pairs[originIndex].track
        if !layoutChanged {
            guard await Self.originalSelectionSettles({ current.exclusive(origin) }) else { return refuse("origin_selection") }
        }
        var rows = capture.tracks
        for i in rows.indices {
            rows[i].physicalBinding = current.pairs[i].track
            rows[i].name = written[i]?.track ?? rows[i].name
        }
        // Issuing a partially redrawn rail retires even the surviving headers'
        // old population. Check the writer's receipts before that happens.
        var rebindings: [Int: ExactTrackNameAdapter.Rebinding] = [:]
        for i in written.keys {
            guard let ref = issued.byTrackIndex[rows[i].id], let proof = nameExecutions[ref]?.inverse,
                  let bind = ExactTrackNameAdapter.rebinding(proof, from: batch, to: current, index: i,
                      rows: rows, origin: origin, snapshot: snapshot) else { return refuse("name_receipt_at_\(i)") }
            rebindings[i] = bind
        }
        guard case .issued(let project) = await ProjectReferenceIssuance.issue(cached: capture.project,
                  registry: registry, snapshot: snapshot),
              let tracks = await TrackReferenceIssuance.issue(for: rows, registry: registry, snapshot: snapshot),
              let strips = await SessionPopulationObservation.issueMixerReferences(current.strips,
                  registry: registry, snapshot: snapshot, stoppingWhen: { !ExactTrackNameAdapter.operationPermitted() })
        else { return refuse("registry issuance") }
        var executions = nameExecutions
        var references: [TargetReference: RestoredName] = [:]
        for (i, bind) in rebindings {
            guard let ref = issued.byTrackIndex[rows[i].id], let target = tracks.byRow[i], let strip = strips[i]
            else { return refuse("issued_pair_at_\(i)") }
            executions[ref]?.inverse = bind(project, target, strip)
            references[ref] = RestoredName(index: i, track: target, strip: strip)
        }
        guard await registry.currentSnapshot == snapshot else { return refuse("closing_snapshot") }
        guard current.originalOwnersHeld(origin) else { return refuse("closing_owners") }
        // Flatten may leave both former members selected.
        guard current.exclusive(origin) || layoutChanged && current.select(origin, permitting: {
            current.originalOwnersHeld(origin)
        }, willWrite: { self.selectionMoved = true }) else { return refuse("origin selection") }
        // The registry reuses the saved-color references for the same physical
        // rows. Each verified inverse rebinds its reference to the restored name.
        restoredProject = project
        if !layoutChanged { restoredTracks = tracks }
        orderedBatch = current
        selectionOrigin = origin
        nameExecutions = executions
        restoredNames = references
    }

    private var restoredProject: TargetReference?
    private var restoredTracks: IssuedTrackReferences?

    static func restoredReferences(project: ProjectInfo, rows: [TrackState], saved: SavedTrackColor.Snapshot,
                                   identities: [Int: String], registry: TargetRegistry, snapshot: TargetRegistrySnapshot)
        async -> (TargetReference, IssuedTrackReferences)? {
        guard rows.count == saved.rail.count,
              rows.allSatisfy({ $0.physicalBinding != nil }),
              zip(rows, saved.rail).allSatisfy({ $0.name.utf8.elementsEqual($1.name.utf8) }),
              identities.allSatisfy({ saved.reading($0.key).row_uuid == $0.value }),
              case .issued(let projectRef) = await ProjectReferenceIssuance.issue(cached: project, registry: registry, snapshot: snapshot),
              let tracks = await TrackReferenceIssuance.issue(for: rows, registry: registry, snapshot: snapshot),
              await registry.currentSnapshot == snapshot else { return nil }
        return (projectRef, tracks)
    }

    // Flatten retires the captured rail and can leave both former members selected.
    // Only the complete original order can authorize the saved color inverse.
    private func renewColorTargets(_ router: ChannelRouter) async {
        guard !writtenColors.isEmpty, createdStacks.isEmpty, let capture = renameCapture,
              let path = capture.project.filePath, let snapshot = layoutSnapshot,
              await registry.currentSnapshot == snapshot, snapshot.projectEpoch == registryProjectEpoch,
              await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
              await cache.getProject().filePath?.utf8.elementsEqual(path.utf8) == true,
              let live = readLayout(), live.groups.isEmpty,
              live.order == capture.tracks.compactMap({ capture.issued?.byTrackIndex[$0.id]?.rawValue }),
              let digest = savedDigest, let origin = selectionOrigin else { return }
        if SavedTrackColor.Reader.live.document()?.modified == true {
            (savedDuringUndo, savedDigest) = await Self.restoredColorDigest(path: path, expected: digest, reader: .live,
                save: OfflineProjectEditor.Session.live(router: router).save) { saved in
                colorGoals.allSatisfy { $0.value.observed(saved)?.value == .int($0.value.after) }
            }
            if savedDuringUndo { saves += 1 }
        }
        guard let restored = readLayout(), restored.order == live.order, restored.groups.isEmpty else { return }
        let headers = restored.order.compactMap { renewedHeaders[$0] }
        guard headers.count == capture.tracks.count,
              let saved = try? SavedTrackColor.Reader.live.read(path), saved.sha == savedDigest,
              colorGoals.allSatisfy({ $0.value.observed(saved)?.value == .int($0.value.after) }),
              let rows = AccessibilityChannel.readTrackStates(from: headers, in: origin.window, runtime: origin.runtime,
                  readingTypeHelp: false, stoppingWhen: { !ExactTrackNameAdapter.operationPermitted() }).states,
              let renewed = await Self.restoredReferences(project: capture.project, rows: rows, saved: saved,
                  identities: Dictionary(uniqueKeysWithValues: colorGoals.values.compactMap { goal in
                      goal.reading.row_uuid.map { (goal.index, $0) }
                  }), registry: registry, snapshot: snapshot) else { return }
        (restoredProject, restoredTracks) = renewed
    }

    private func colorTargetName(_ ref: TargetReference, _ goal: ColorGoal) -> String {
        if layoutChanged, let proof = nameExecutions[ref]?.inverse,
           let effect = ExactTrackNameAdapter.recordedNameEffect(proof) { return effect.trackName }
        return goal.name
    }

    private func renewedColorBindings() async -> [Int: AXTrackBinding.Binding]? {
        guard let restoredTracks, await registry.currentSnapshot == layoutSnapshot else { return nil }
        var bindings: [Int: AXTrackBinding.Binding] = [:]
        for (ref, goal) in changedColors {
            guard restoredTracks.byRow.indices.contains(goal.index), let fresh = restoredTracks.byRow[goal.index],
                  let current = await registry.resolve(fresh), let track = current.physicalTrack,
                  let header = renewedHeaders[ref.rawValue], CFEqual(header, track.header),
                  current.descriptor.trackName.utf8.elementsEqual(colorTargetName(ref, goal).utf8) else { return nil }
            bindings[goal.index] = track
        }
        let indices = bindings.keys.sorted()
        guard AXTrackBinding.Binding.currentIndices(of: indices.compactMap { bindings[$0] }).compactMap({ $0 }) == indices
        else { return nil }
        return bindings
    }

    private var retainedColorSamples: [TargetReference: ObservedState] = [:]

    func performColor(_ step: SagaStep, router: ChannelRouter) async -> CallTool.Result {
        let start = ContinuousClock.now
        defer { logOrganizeTime(step, phase: "write", start: start) }
        func refused(_ check: String) -> CallTool.Result {
            if !plan.steps.contains(step) { recordCheck(step, check) }
            return toolStateCResult(.staleTargetReference, hint: "The saved color target or original selection changed.",
                             extras: ["write_attempted": false])
        }
        let goals = changedColors
        let restoring = step.params["color"] == Self.colorValue(goals.mapValues(\.before))
        guard supports(step), let batch = orderedBatch, let origin = selectionOrigin,
              let originIndex = renameCapture?.tracks.firstIndex(where: { $0.selectionReadback == true }),
              let path = renameCapture?.project.filePath, let digest = savedDigest,
              writtenColors == (restoring ? Set(goals.keys) : []),
              await projectIsCurrent(allowPendingCancellation: restoring) else { return refused("color_target") }
        if layoutChanged {
            guard restoring, restoredTracks != nil else { return refused("color_references") }
        } else if !batch.exclusive(origin) { return refused("color_selection") }
        let needsRenewal = layoutChanged || restoredTracks != nil
        let renewed = needsRenewal ? await renewedColorBindings() : nil
        if needsRenewal && renewed == nil { return refused("color_bindings") }
        var entries: [SavedTrackColor.Writer.Entry] = []
        for (ref, goal) in goals {
            if !layoutChanged {
                let track = renewed?[goal.index] ?? goal.track
                guard let current = await registry.resolve(restoredTracks?.byRow[goal.index] ?? ref),
                      current.physicalTrack?.matches(track) == true,
                      batch.index(track) == goal.index, batch.pairs.indices.contains(goal.index),
                      batch.holds(batch.pairs[goal.index]), batch.headerMatches(batch.pairs[goal.index], allowed: [goal.name])
                else { return refused("color_pair") }
            }
            entries.append(.init(index: goal.index, name: colorTargetName(ref, goal), binding: goal.reading,
                expected: restoring ? goal.after : goal.before, color: restoring ? goal.before : goal.after))
        }
        let writer = SavedTrackColor.Writer(reader: .live, select: { indices in
            let surface = AXTrackStackSurface(runtime: origin.runtime, project: (origin.window, origin.document))
            return surface.select(rows: indices, permittingWrite: {
                guard ExactTrackNameAdapter.operationPermitted(),
                      goals.values.allSatisfy({ goal in
                          if let renewed { return renewed[goal.index]?.currentIndex() == goal.index }
                          return batch.index(goal.track) == goal.index
                      }) else { return false }
                self.selectionMoved = true
                return true
            })
        }, selected: { AXLogicProElements.selectedTrackIndices(runtime: origin.runtime) },
            press: SavedTrackColor.pressSwatch, save: OfflineProjectEditor.Session.live(router: router).save,
            clearRegions: SavedTrackColor.clearRegionSelection)
        let regions = ControlSelection.RegionLoan()
        regions.capture(.production)
        let outcome = await writer.apply(path: path, entries: entries, expectedDigest: digest)
        saves += outcome.saves
        // Restoring the selection can itself redraw the origin. Use the same
        // header-bound selector as the swatches, then renew only after it settles.
        let returned = (renewed == nil && batch.exclusive(origin)) || (!outcome.lastSelection.isEmpty &&
            AXTrackStackSurface(runtime: origin.runtime, project: (origin.window, origin.document))
                .select(rows: [originIndex], permittingWrite: {
                    ExactTrackNameAdapter.operationPermitted() &&
                        (renewed != nil || batch.originalOwnersHeld(origin)) &&
                        AXLogicProElements.selectedTrackIndices(runtime: origin.runtime) == outcome.lastSelection
                }))
        if !returned { Log.info("Color batch refused: selection restoration", subsystem: "ax") }
        let extras = (["write_attempted": outcome.attempted, "observation": outcome.reason, "saves": outcome.saves,
            "selection_restoration": returned ? "restored" : "not_restored"] as [String: Any]).merging(regions.finish()) { _, new in new }
        if outcome.verified, let sha = outcome.digest {
            savedDigest = sha
            writtenColors = restoring ? [] : Set(goals.keys)
            if returned {
                if !restoring {
                    guard let capture = renameCapture, let current = batch.renewed(capture),
                          current.exclusive(origin) else {
                        Log.info("Color batch refused: renewed census or origin selection", subsystem: "ax")
                        return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras), isError: true)
                    }
                    orderedBatch = current
                }
                return toolTextResult(HonestContract.encodeStateA(extras: extras))
            }
        }
        if !outcome.verified { Log.info("Colour step ended: attempted=\(outcome.attempted) \(outcome.reason)", subsystem: "saga") }
        if !outcome.attempted && returned {
            return toolStateCResult(.staleTargetReference, hint: "The saved color target or original selection changed.",
                                    extras: ["write_attempted": false, "reason": outcome.reason])
        }
        return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras), isError: true)
    }

    private func logOrganizeTime(_ step: SagaStep, phase: String, start: ContinuousClock.Instant) {
        guard orderedBatch != nil else { return }
        let elapsed = start.duration(to: .now).components
        Log.info("organize_step operation=\(step.operationID.rawValue) phase=\(phase) ms=\(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)", subsystem: "ax")
    }

    private func batch(for step: SagaStep) async -> ExactTrackNameAdapter.OrderedBatch? {
        guard let orderedBatch, !plan.steps.contains(step) else { return orderedBatch }
        guard step.operationID == .tracksRename else { return nil }
        func lost(_ check: String) -> ExactTrackNameAdapter.OrderedBatch? {
            loseNames(check)
            recordCheck(step, check)
            return nil
        }
        if let namesLost { recordCheck(step, namesLost); return nil }
        guard let origin = selectionOrigin else { return lost("selection_origin") }
        guard let goal = changedNameGoals.first(where: { $0.reference == step.targetRef }) else { return lost("name_goal") }
        if layoutChanged || sortAttempted || !restoredNames.isEmpty {
            guard restoredNames[goal.reference] != nil else { return lost("restored_reference") }
        } else if orderedBatch.index(goal.binding) == nil { return lost("header_position") }
        guard await Self.originalSelectionSettles({ orderedBatch.exclusive(origin) }) else {
            return lost(orderedBatch.redrawCheck() ?? "origin_selection")
        }
        return orderedBatch
    }

    func readState(_ step: SagaStep) async -> ObservedState? {
        let inverse = !plan.steps.contains(step)
        let start = ContinuousClock.now
        defer { logOrganizeTime(step, phase: "read", start: start) }
        if inverse, inspectedLayout, !layoutChanged, !sortAttempted, let orderedBatch,
           step.operationID == .tracksRename || step.operationID == .tracksSetColorVerified {
            await recoverInspectedLayout(orderedBatch)
        }
        let batch = await batch(for: step)
        if inverse, step.operationID == .tracksRename, orderedBatch != nil, batch == nil { return nil }
        return await ExactTrackNameAdapter.$orderedBatch.withValue(batch) {
            await readStateHeld(step)
        }
    }

    private func readStateHeld(_ step: SagaStep) async -> ObservedState? {
        func refused(_ check: String) -> ObservedState? {
            if !plan.steps.contains(step) { recordCheck(step, check) }
            Log.info("Repair read refused: \(check)", subsystem: "ax")
            return nil
        }
        if isLayoutStep(step) {
            if plan.steps.contains(step) { inspectedLayout = true }
            guard let live = readLayout(onRefusal: { check in
                if !restoredNames.isEmpty { loseNames(check) }
                if !plan.steps.contains(step) { recordCheck(step, check) }
            }) else { return nil }
            if !layoutChanged, !live.structure.stacks.isEmpty, let batch = orderedBatch, let origin = selectionOrigin {
                let status = batch.redrawCheck() ?? (batch.exclusive(origin) ? "held" : "origin_selection")
                Log.info("Name batch after stack disclosure: \(status)", subsystem: "ax")
            }
            if !restoredNames.isEmpty, namesLost == nil, let capture = renameCapture,
               !live.groups.isEmpty || live.order != capture.tracks.compactMap({ capture.issued?.byTrackIndex[$0.id]?.rawValue }) {
                loseNames("layout_changed")
                recordCheck(step, "layout_changed")
            }
            return layoutObservation(step, order: live.order, groups: live.groups)
        }
        if step.operationID == .tracksSetColorVerified {
            guard supports(step), let path = renameCapture?.project.filePath else { return refused("color_target") }
            guard await projectIsCurrent(allowPendingCancellation: true) else { return refused("color_project") }
            guard let batch = orderedBatch else { return refused("color_batch") }
            let saved: SavedTrackColor.Snapshot
            do { saved = try SavedTrackColor.Reader.live.read(path) }
            catch let failure as SavedTrackColor.Failure where failure.description == "modified" {
                return refused("color_unsaved_changes")
            } catch { return refused("color_file") }
            guard saved.sha == savedDigest else { return refused("color_digest") }
            if layoutChanged || restoredTracks != nil, await renewedColorBindings() == nil { return refused("color_bindings") }
            var readings: [TargetReference: ObservedState] = [:]
            for (ref, goal) in changedColors {
                if !layoutChanged, restoredTracks == nil, batch.index(goal.track) != goal.index { return refused("color_position") }
                guard let reading = goal.observed(saved) else { return refused("color_identity") }
                guard reading.value == .int(writtenColors.contains(ref) ? goal.after : goal.before) else { return refused("color_value") }
                readings[ref] = reading
            }
            return colorSample(readings) ?? refused("color_sample")
        }
        if step.operationID == .mixerSetOutputVerified, outputTask != nil { return await readOutputState(step) }
        if step.operationID == .tracksSortVerified, sortTask != nil { return await readSortState(step) }
        if let goal = changedNameGoals.first(where: { $0.reference == step.targetRef }), let capture = renameCapture {
            guard supports(step) else { return refused("name_step") }
            guard await projectIsCurrent(allowPendingCancellation: true) else { return refused("name_project") }
            guard originalSelectionHeld() else { return refused("original_selection") }
            let execution = nameExecutions[goal.reference]
            let observed: String?
            if let batch = ExactTrackNameAdapter.orderedBatch {
                // The ordered census already bound the peers. Read only this
                // physical pair between the registry and selection bookends.
                let effect = execution?.inverse.flatMap(ExactTrackNameAdapter.recordedNameEffect)
                let expected = effect?.trackName ?? goal.before
                let renewed = restoredNames[goal.reference]
                guard let snapshot = renewed == nil ? capture.targetSnapshot : layoutSnapshot,
                      await registry.currentSnapshot == snapshot else { return refused("snapshot") }
                guard let index = renewed?.index ?? batch.index(goal.binding) else { return refused("header position") }
                let pair = batch.pairs[index]
                guard let ref = renewed?.strip ?? capture.mixerReference(at: index),
                      let original = capture.channelStrips[index].physicalBinding,
                      await registry.resolve(ref)?.physicalMixerStrip?.matches(renewed == nil ? original : pair.strip) == true
                else { return refused("registered strip") }
                guard await registry.resolve(renewed?.track ?? goal.reference)?.physicalTrack?.matches(pair.track) == true
                else { return refused("registered header") }
                guard effect?.matches(pair) != false else { return refused("name receipt") }
                guard batch.holds(pair) else { return refused("initial pair position") }
                guard case .success(let label?) = AXPluginInstanceIdentity.stripNameResult(pair.strip.strip,
                        runtime: goal.binding.runtime.ax, batching: true),
                      ExactTrackNameAdapter.stripMatches(label, expected: effect?.stripName ?? expected,
                        strip: pair.strip.strip, runtime: goal.binding.runtime.ax) else { return refused("strip name") }
                guard batch.headerMatches(pair, allowed: [expected]) else { return refused("header name") }
                guard batch.holds(pair) else { return refused("closing pair position") }
                guard await registry.currentSnapshot == snapshot else { return refused("closing snapshot") }
                observed = expected
            } else if let proof = execution?.inverse {
                observed = await ExactTrackNameAdapter.readOwnedCoupledName(proof,
                    preserveCurrentPeers: step.params["name"] == .string(goal.before), ownedPeerEffects: ownedNameEffects)
            } else if execution?.ran == true, execution?.inverse == nil, step.params["name"] == .string(goal.before) {
                guard let proof = execution?.restored else { return refused("restored_proof") }
                observed = await ExactTrackNameAdapter.readOwnedCoupledName(proof)
            } else {
                observed = await ExactTrackNameAdapter.readCapturedCoupledName(nameAction(goal),
                    capture: capture, registry: registry,
                    preserveCurrentPeers: execution?.inverse != nil && step.params["name"] == .string(goal.before),
                    capturedRead: execution?.capturedRead,
                    ownedPeerEffects: step.params["name"] == .string(goal.before) ? [] : ownedNameEffects)
            }
            let binding = restoredNames[goal.reference].flatMap { orderedBatch?.pairs[$0.index].track } ?? goal.binding
            guard let name = observed else { return refused("coupled_name") }
            guard let initialIndex = ExactTrackNameAdapter.nameIndex(binding) else { return refused("closing_header") }
            guard await projectIsCurrent(allowPendingCancellation: true) else { return refused("closing_project") }
            guard originalSelectionHeld() else { return refused("closing_selection") }
            var index = initialIndex
            if step.params["name"] == .string(goal.before), let original = execution?.restoredInputControl {
                guard original.owner.currentIndex(runtime: goal.binding.runtime) != nil else { return refused("input_control") }
                // The deciding name read can itself redraw native controls.
                // Corroborate the actual retained input after that final read.
                let input = AXLogicProElements.inputSlotRead(in: original.owner.strip, runtime: goal.binding.runtime.ax)
                guard case .source(let label) = input.reading, let control = input.control,
                      original.matches(.init(owner: original.owner, control: control, source: label)),
                      original.owner.currentIndex(runtime: goal.binding.runtime) != nil,
                      let currentIndex = goal.binding.currentIndex(),
                      await projectIsCurrent(allowPendingCancellation: true), originalSelectionHeld(),
                      case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(
                        original.owner.window, runtime: goal.binding.runtime),
                      currentDocument.utf8.elementsEqual(document.utf8) else { return refused("input_control") }
                index = currentIndex
            }
            let evidence = SagaReadEvidence(readSource: .axTrackName, provenance: .liveIndependent,
                trackIndex: index, projectReference: projectRef.rawValue, field: "name",
                observed: .string(name), sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
            return .init(value: .string(name), evidence: evidence.summary, read: evidence)
        }
        guard supports(step), let (value, _) = await reading() else { return refused("mixer_visibility") }
        let evidence = SagaReadEvidence(readSource: .axProjectMixerVisibility, provenance: .liveIndependent,
            trackIndex: nil, projectReference: (sortProject ?? projectRef).rawValue, field: "mixer_visible",
            observed: .bool(value), sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
        return .init(value: .bool(value), evidence: evidence.summary, read: evidence)
    }

    var sendReadFailure: (stage: String, reason: String)?
    private var firstReceiverFailure: String?
    private var outputReadFailure: (stage: String, reason: String)?

    func beforeStateIssue(_ issue: [String: Any]) -> [String: Any] {
        if issue["operation_id"] as? String == "mixer.set_send_output_verified" {
            let failure = sendReadFailure ?? (stage: "send_before_state", reason: "no_send_evidence")
            return issue.merging(["stage": failure.stage, "reason": failure.reason]) { _, new in new }
        }
        guard issue["operation_id"] as? String == "mixer.set_output_verified" else { return issue }
        if let firstReceiverFailure {
            return issue.merging(["stage": "bus_prerequisites", "reason": firstReceiverFailure]) { _, new in new }
        }
        let failure = outputReadFailure ?? (stage: "output_before_state", reason: "no_output_evidence")
        return issue.merging(["stage": failure.stage, "reason": failure.reason]) { _, new in new }
    }

    // The routing reader resolves the unique slot again after menu dismissal.
    // Its returned control can be new, but the owner and endpoint must survive.
    static func checkedInputAgrees(_ returned: AXMixerInputSlotBinding?, with original: AXMixerInputSlotBinding) -> Bool {
        guard let returned else { return false }
        return returned.owner.matches(original.owner) && returned.source.utf8.elementsEqual(original.source.utf8)
    }

    static func routingProof(_ pair: AccessibilityChannel.HeldSelectionAssociation.Pair,
        restorationBaseline: AccessibilityChannel.HeldSelectionAssociation? = nil,
        refused: (String) -> Void) -> AccessibilityChannel.HeldSelectionAssociation? {
        guard let proof = AccessibilityChannel.HeldSelectionAssociation(window: pair.track.window,
            logic: pair.track.runtime, expectedProject: nil, requiresProjectReference: false,
            allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true,
            restorationBaseline: restorationBaseline, retainedMixerSource: pair.strip)
        else { refused("selection_association_unavailable"); return nil }
        guard CFEqual(proof.headers[proof.originalIndex], pair.track.header)
        else { refused("selected_header_mismatch"); return nil }
        // A verified name write can intentionally leave focus on the rail.
        // Its original baseline remains held until the caller restores it.
        guard CFEqual(proof.mixer, pair.strip.mixer),
              proof.document.utf8.elementsEqual(pair.strip.document.utf8),
              proof.strips.filter({ CFEqual($0, pair.strip.strip) }).count == 1,
              restorationBaseline != nil || proof.hasOriginalSourceFocus(pair.strip)
        else {
            let members = proof.strips.indices.filter { CFEqual(proof.strips[$0], pair.strip.strip) }
            let selected: [AXUIElement]? = AXHelpers.getAttribute(proof.mixer,
                kAXSelectedChildrenAttribute as String, runtime: pair.track.runtime.ax)
            let indices = selected?.map { child in proof.strips.firstIndex { CFEqual($0, child) } ?? -1 }
            Log.info("Routing source mismatch header=\(proof.originalIndex) retained=\(members) selected=\(String(describing: indices)) mixer=\(CFEqual(proof.mixer, pair.strip.mixer)) document=\(proof.document.utf8.elementsEqual(pair.strip.document.utf8))", subsystem: "saga")
            refused("mixer_source_mismatch")
            return nil
        }
        guard proof.permitsRead() else { refused("association_custody_lost"); return nil }
        return proof
    }

    private func heldOutputProof(_ pair: AccessibilityChannel.HeldSelectionAssociation.Pair,
                                 restorationBaseline: AccessibilityChannel.HeldSelectionAssociation? = nil) -> AccessibilityChannel.HeldSelectionAssociation? {
        guard let task = nameFootprintTask, pair.track.matches(task.pair.track),
              pair.track.currentIndex() != nil, pair.strip.document.utf8.elementsEqual(document.utf8)
        else { outputReadFailure = ("native_proof", "original_track_or_document_changed"); return nil }
        return Self.routingProof(pair, restorationBaseline: restorationBaseline) {
            outputReadFailure = ("native_proof", $0)
        }
    }

    /// Preserve every captured field and peer owner. Only this task's independently checked
    /// output may differ. Unrequested unknown routing displays need two fresh agreeing
    /// observations; no already-known field or native source may become a new baseline.
    private func outputFootprintHeld(pair: AccessibilityChannel.HeldSelectionAssociation.Pair,
                                     assignment: OutputAssignment, popup: AXUIElement? = nil,
                                     ownedNamePreview: [String]? = nil, ownedNameEditor: AXUIElement? = nil,
                                     ownedStripNamePreview: [String]? = nil,
                                     verifiedNameEffect: ExactTrackNameAdapter.VerifiedNameEffect? = nil,
                                     taskOverride: OutputTask? = nil,
                                     ownedSendChange: AccessibilityChannel.ChangedSendObservation? = nil,
                                     ownedSendRemoval: AccessibilityChannel.RemovedSendObservation? = nil) -> Bool {
        outputPeerReadbackUnavailable = false
        peersUndrawn = false
        var stage = "retained_task", accepted = false
        defer {
            if !accepted { outputReadFailure = ("output_footprint", stage) }
            if !accepted, popup != nil || taskOverride != nil {
                Log.info("Canonical output footprint refused at \(stage)", subsystem: "saga")
            }
        }
        guard let task = taskOverride ?? nameFootprintTask, let proof = outputProof else { return false }
        let runtime = pair.track.runtime
        @Sendable func permitted() -> Bool {
            guard let proof = self.outputProof else { return false }
            if let editor = ownedNameEditor, let names = ownedNamePreview {
                return (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                    && ExactTrackNameAdapter.permitsCoupledEditorRead(editor, pair: pair, names: names, transportProof: proof)
            }
            return (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                && (popup.map { proof.permitsOwnedPopupRead($0,
                    nativeSource: assignment == .noOutput ? pair.strip : nil) } ?? proof.permitsRead())
        }
        stage = "initial_custody"
        guard permitted(), pair.track.matches(task.pair.track),
              outputRenewal.map { renewal in
                  renewal.pair.strip.matches(pair.strip) && renewal.pair.track.matches(task.pair.track)
                      && (ownedNameEditor != nil || renewal.permits(runtime: runtime, ownedPopup: popup,
                        nativeOutputPopup: assignment == .noOutput))
              } ?? true,
              proof.headers.count == task.capture.tracks.count,
              zip(proof.headers, task.capture.tracks).allSatisfy({ header, row in
                  row.physicalBinding.map { CFEqual($0.header, header) } == true
              }) else { return false }
        // One sample lies between two complete proofs, above and below. Before each Help
        // read only the witness is renewed: the complete proof there took 141 s for one
        // sample of 37 strips with the name editor open (13.0.1, 12-28).
        stage = "sample_witness"
        guard let witness = proof.sampleWitness() else { return false }
        let metadataStopped: @Sendable () -> Bool = {
            (try? SessionPopulationObservation.requireOwnedAcquisition()) == nil
        }
        func sampleFields() -> ([TrackState]?, [ChannelStripState]?) {
            return AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: true, stop: { !proof.holds(witness) })) {
                let tracks = AccessibilityChannel.soloPresentationSafeTrackStates(
                    AccessibilityChannel.readTrackStates(from: proof.headers, in: pair.track.window,
                        runtime: runtime, readingTypeHelp: false, stoppingWhen: metadataStopped).states)
                let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: pair.strip.mixer, runtime: runtime.ax)
                    .flatMap { AccessibilityChannel.readChannelStrips(from: $0.strips, runtime: runtime,
                        window: pair.strip.window, mixer: pair.strip.mixer, readingScalarHelp: false,
                        // Each strip gets its own synchronous extraction, including on
                        // corroboration, after popup dismissal and at the deciding leaf.
                        batchingRouting: true, stoppingWhen: metadataStopped) }
                return (tracks, strips)
            }
        }
        let fields = sampleFields()
        stage = "track_sample_unavailable"
        guard let tracks = fields.0 else { return false }
        stage = "strip_sample_unavailable"
        guard let strips = fields.1 else { return false }
        stage = "sample_custody_lost"
        guard permitted() else { return false }
        stage = "track_count_changed"
        guard tracks.count == task.capture.tracks.count else { return false }
        stage = "track_owner_changed"
        guard zip(tracks, task.capture.tracks).allSatisfy({ current, original in
                  // JSON intentionally omits native custody. A later restored
                  // scope cannot authenticate an earlier foreign/unknown sample.
                  // This non-navigating reader does not create a new exposure;
                  // preserve the original lifetime instead of adopting another.
                  guard let owner = original.physicalBinding, let observed = current.physicalBinding,
                        owner.exposure?.isCurrent ?? true else { return false }
                  return CFEqual(observed.window, owner.window) && CFEqual(observed.header, owner.header)
                      && observed.document.utf8.elementsEqual(owner.document.utf8)
              }) else { return false }
        stage = "strip_count_changed"
        guard strips.count == task.capture.channelStrips.count else { return false }
        stage = "source_strip_owner_changed"
        guard let index = task.capture.channelStrips.firstIndex(where: { $0.physicalBinding?.matches(task.pair.strip) == true }),
              strips[index].physicalBinding?.matches(pair.strip) == true else { return false }
        stage = "source_output_label_unavailable"
        guard let label = strips[index].output.flatMap(OutputAssignment.observed(slotLabel:)) else { return false }
        stage = "source_output_disagrees_with_assignment"
        guard label == assignment else { return false }
        if let renewal = outputRenewal {
            stage = "renewed_census"
            // This owned original-header receipt holds the entire new census.
            // It corroborates aggregate preserved values; it neither rebinds
            // retired peer references nor grants any peer mutation authority.
            guard strips.count == renewal.observation.strips.count,
                  zip(strips, renewal.observation.strips).allSatisfy({ row, held in
                      row.physicalBinding?.matches(.init(window: renewal.pair.strip.window,
                          mixer: renewal.pair.strip.mixer, strip: held, document: renewal.pair.strip.document)) == true
                  }) else { return false }
        }
        for row in strips.indices {
            stage = "peer_owner_\(row)"
            if outputRenewal == nil, row != index,
               strips[row].physicalBinding?.matches(task.capture.channelStrips[row].physicalBinding ?? pair.strip) != true { return false }
            stage = "volume_unread_or_changed_\(row)"
            guard let volume = strips[row].volumeReadback, volume == task.capture.channelStrips[row].volumeReadback else { return false }
            stage = "pan_unread_or_changed_\(row)"
            guard let pan = strips[row].panReadback, pan == task.capture.channelStrips[row].panReadback else { return false }
            stage = "plugins_unread_\(row)"
            guard strips[row].pluginsFullyObserved == true else {
                if row != index, Self.isUndrawnPeer(captured: task.capture.channelStrips[row], live: strips[row]) {
                    peersUndrawn = true
                    outputPeerReadbackUnavailable = true
                }
                if taskOverride != nil {
                    Log.info("Canonical Send protected row \(row): volume_read=\(strips[row].volumeReadback != nil),volume_held=\(task.capture.channelStrips[row].volumeReadback != nil),volume_equal=\(strips[row].volumeReadback == task.capture.channelStrips[row].volumeReadback),pan_read=\(strips[row].panReadback != nil),pan_held=\(task.capture.channelStrips[row].panReadback != nil),pan_equal=\(strips[row].panReadback == task.capture.channelStrips[row].panReadback),plugins_read=\(strips[row].pluginsFullyObserved == true)", subsystem: "saga")
                }
                return false
            }
        }
        var expected = task.capture.channelStrips
        // Keep all comparable peer fields. A clipped label on an unrelated
        // channel is neither a route edit nor evidence about a receiver.
        if task.creationBus == nil, outputTask?.creationBus == nil,
           let population = task.capture.freshPopulation, population.checkedOutputs.isEmpty,
           population.checkedInputs.isEmpty, population.namingSelectionPreserved {
            let affected = Set(task.prerequisiteBuses + [sendTask?.before, sendTask?.desired].compactMap { assignment -> Int? in
                if case .bus(let number)? = assignment { return number }
                return nil
            })
            for i in expected.indices where i != index {
                let old = expected[i], live = strips[i]
                if [old.input, live.input].compactMap({ $0.flatMap(AuxBus.number) }).contains(where: affected.contains) {
                    continue
                }
                if old.inputObservation?.state == .unreadable || live.inputObservation?.state == .unreadable {
                    expected[i].input = live.input
                    expected[i].inputObservation = live.inputObservation
                    recordUnreadPeers([i])
                }
                if [old, live].contains(where: { row in
                    row.outputObservation?.state == .unreadable || row.output.map {
                        AXLocalePolicy.outputPopupOutputSubmenuTitle.matches($0, mode: .exact)
                    } == true
                }) {
                    expected[i].output = live.output
                    expected[i].outputObservation = live.outputObservation
                    recordUnreadPeers([i])
                }
            }
        }
        // The owned row was freshly read and already proved to encode `assignment` above.
        // Preserve that paired display/observation even for a no-op assignment: capture-time
        // rows can predate output observations, and treating corroborating evidence as drift
        // makes an unchanged physical output fail its own final footprint check.
        expected[index].output = strips[index].output
        expected[index].outputObservation = strips[index].outputObservation
        if let ownedSendChange {
            stage = "owned_send_effect"
            guard taskOverride != nil, let sendTask,
                  ownedSendChange.checkedBefore == sendTask.before,
                  ownedSendChange.checkedAfter == sendTask.desired,
                  ownedSendChange.source.pair.track.matches(pair.track),
                  let captured = expected[index].sendSlots, let current = strips[index].sendSlots,
                  AccessibilityChannel.ChangedSendObservation.protectedSlots(captured, ordinal: sendTask.ordinal)
                    == AccessibilityChannel.ChangedSendObservation.protectedSlots(ownedSendChange.footprint, ordinal: sendTask.ordinal),
                  current == ownedSendChange.footprint else { return false }
            // Only the already-owned destination display can differ. All
            // scalars, slots, peer fields and the fresh checked menu stay exact.
            expected[index].sendSlots = captured.map { slot in
                var value = slot
                if slot.ordinal == sendTask.ordinal {
                    value.destinationDisplay = current.first { $0.ordinal == slot.ordinal }?.destinationDisplay
                }
                return value
            }
        }
        if let ownedSendRemoval {
            stage = "owned_send_removal_effect"
            guard taskOverride != nil, ownedSendChange == nil, let sendTask, sendTask.desired == nil,
                  ownedSendRemoval.checkedDestination == sendTask.before,
                  ownedSendRemoval.before.ordinal == sendTask.ordinal,
                  ownedSendRemoval.source.pair.track.matches(pair.track),
                  ownedSendRemoval.permits(runtime: runtime),
                  let captured = expected[index].sendSlots, let current = strips[index].sendSlots,
                  captured.count == 2, captured.contains(ownedSendRemoval.before),
                  current == [.init(ordinal: 0, state: .observedEmpty)] else { return false }
            // The request-local removal proof authenticates this exact singleton
            // empty footprint. No other captured or peer field may change.
            expected[index].sendSlots = current
        }
        var expectedTrackRows = AccessibilityChannel.soloPresentationSafeTrackStates(task.capture.tracks)
            ?? task.capture.tracks
        func effectMatchesSource(_ effect: ExactTrackNameAdapter.VerifiedNameEffect) -> Bool {
            if effect.matches(pair) { return true }
            // A name receipt predates this plan's own output replacement. Only
            // its original-header renewal can carry those frozen name bytes to
            // the new source; labels and equal ordinals cannot establish it.
            guard let renewal = outputRenewal,
                  renewal.original.matches(task.pair.strip),
                  renewal.pair.track.matches(pair.track), renewal.pair.strip.matches(pair.strip),
                  effect.matches(.init(track: renewal.originalTrack, strip: renewal.original)) else { return false }
            return renewal.permits(runtime: runtime, ownedPopup: popup)
        }
        if let effect = verifiedNameEffect {
            guard effectMatchesSource(effect),
                  let goal = changedNameGoals.first(where: { $0.reference == task.reference }),
                  let row = expectedTrackRows.firstIndex(where: { $0.physicalBinding?.matches(goal.binding) == true }),
                  [goal.before, goal.name].contains(where: { effect.trackName.utf8.elementsEqual($0.utf8) }),
                  [goal.before, goal.name].contains(where: { effect.stripName.utf8.elementsEqual($0.utf8) }),
                  tracks[row].name.utf8.elementsEqual(effect.trackName.utf8),
                  strips[index].name?.utf8.elementsEqual(effect.stripName.utf8) == true else { return false }
            expectedTrackRows[row].name = effect.trackName
            expected[index].name = effect.stripName
        } else if let allowed = ownedNamePreview {
            let stripAllowed = ownedStripNamePreview ?? allowed
            guard let goal = changedNameGoals.first(where: { $0.reference == task.reference }),
                  allowed.allSatisfy({ $0.utf8.elementsEqual(goal.before.utf8) || $0.utf8.elementsEqual(goal.name.utf8) }),
                  stripAllowed.allSatisfy({ $0.utf8.elementsEqual(goal.before.utf8) || $0.utf8.elementsEqual(goal.name.utf8) }),
                  let row = expectedTrackRows.firstIndex(where: { $0.physicalBinding?.matches(goal.binding) == true }),
                  allowed.contains(where: { tracks[row].name.utf8.elementsEqual($0.utf8) }),
                  let stripName = strips[index].name,
                  stripAllowed.contains(where: { stripName.utf8.elementsEqual($0.utf8) }) else { return false }
            // The existing writer alone admits its exact name preview. All
            // non-name fields and every peer still match the captured baseline.
            expectedTrackRows[row].name = tracks[row].name
            expected[index].name = stripName
        } else if let goal = changedNameGoals.first(where: { $0.reference == task.reference }),
           let execution = nameExecutions[goal.reference] {
            // Only this adapter's actual coupled-name receipt may revise the
            // protected baseline. Current labels never manufacture that receipt.
            if let receipt = execution.inverse ?? execution.restored {
                guard let effect = ExactTrackNameAdapter.recordedNameEffect(receipt), effectMatchesSource(effect),
                      effect.trackName.utf8.elementsEqual((execution.inverse != nil ? goal.name : goal.before).utf8),
                      let row = expectedTrackRows.firstIndex(where: { $0.physicalBinding?.matches(goal.binding) == true }) else { return false }
                expectedTrackRows[row].name = effect.trackName
                expected[index].name = effect.stripName
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        stage = "encoded_values"
        guard let expectedTracks = try? encoder.encode(expectedTrackRows),
              let currentTracks = try? encoder.encode(tracks),
              let expectedStrips = try? encoder.encode(expected), let currentStrips = try? encoder.encode(strips) else { return false }
        var valuesAgree = expectedTracks == currentTracks && expectedStrips == currentStrips
        if !valuesAgree, expectedTracks == currentTracks, taskOverride != nil, let sendTask,
           case .bus = sendTask.before, case .bus? = sendTask.desired,
           changedNameGoals.count == 1, outputRenewal != nil {
            // This bounded named Send owns only its source. Protect every captured
            // selected/checked row through the already-validated ordered renewal;
            // a newly readable peer supplies no receiver or write authority.
            var protected = [task.pair.strip, pair.strip]
            if let population = task.capture.freshPopulation {
                protected += population.selectionAssociations.map(\.strip)
                protected += population.checkedOutputs.map(\.source)
                protected += population.checkedInputs.map(\.receiver)
            }
            for row in expected.indices {
                if let owner = expected[row].physicalBinding,
                   protected.contains(where: { $0.matches(owner) }), let current = strips[row].physicalBinding {
                    protected.append(current)
                }
            }
            if AccessibilityChannel.onlyPeerDisplaysBecameReadable(before: expected, after: strips, protecting: protected) {
                stage = "corroborating_peer_displays"
                let corroborated = sampleFields()
                guard let nextTracks = corroborated.0, let nextStrips = corroborated.1, permitted(),
                      nextTracks.count == tracks.count, nextStrips.count == strips.count,
                      (try? encoder.encode(nextTracks)) == currentTracks,
                      (try? encoder.encode(nextStrips)) == currentStrips,
                      zip(tracks, nextTracks).allSatisfy({ old, new in
                          guard let a = old.physicalBinding, let b = new.physicalBinding,
                                a.exposure?.isCurrent ?? true, b.exposure?.isCurrent ?? true else { return false }
                          return a.matches(b)
                      }),
                      zip(strips, nextStrips).allSatisfy({ old, new in
                          guard let owner = old.physicalBinding, new.physicalBinding?.matches(owner) == true,
                                old.volumeReadback == new.volumeReadback, old.panReadback == new.panReadback,
                                new.pluginsFullyObserved == true else { return false }
                          switch (old.inputSlotBinding, new.inputSlotBinding) {
                          case (nil, nil): return true
                          case (.some(let a), .some(let b)): return a.matches(b)
                          default: return false
                          }
                      }) else { return false }
                valuesAgree = true
            }
        }
        if !valuesAgree {
            // Compare already-sampled schema fields only; no extra host reads
            // or value/name disclosure, and no acceptance change.
            var changed: [String] = []
            var onlyMissingPeerRouting = expectedTracks == currentTracks
            var missingPeerRouting = false
            func outputReadbackBecameUnavailable(_ row: Int) -> Bool {
                guard let oldLabel = expected[row].output,
                      let oldObservation = expected[row].outputObservation,
                      oldObservation.state == .observedDestination,
                      oldObservation.destination == oldLabel,
                      OutputAssignment.observed(slotLabel: oldLabel) != nil,
                      let newObservation = strips[row].outputObservation else { return false }
                switch newObservation.state {
                case .unreadable:
                    return strips[row].output == nil && newObservation.destination == nil
                case .observedDestination:
                    guard let newLabel = strips[row].output,
                          newObservation.destination == newLabel else { return false }
                    return OutputAssignment.observed(slotLabel: newLabel) == nil
                case .noSlot:
                    return false
                }
            }
            func inputReadbackBecameUnavailable(_ row: Int) -> Bool {
                guard let oldSource = expected[row].input,
                      let oldObservation = expected[row].inputObservation,
                      oldObservation.state == .observedSource,
                      oldObservation.source == oldSource,
                      strips[row].input == nil,
                      let newObservation = strips[row].inputObservation,
                      newObservation.state == .unreadable,
                      newObservation.source == nil else { return false }
                return true
            }
            for (domain, oldData, newData) in [("tracks", expectedTracks, currentTracks), ("strips", expectedStrips, currentStrips)] {
                guard let old = try? JSONSerialization.jsonObject(with: oldData) as? [[String: Any]],
                      let new = try? JSONSerialization.jsonObject(with: newData) as? [[String: Any]] else {
                    onlyMissingPeerRouting = false; continue
                }
                for (row, pair) in zip(old, new).enumerated() {
                    let keys = Set(pair.0.keys).union(pair.1.keys).filter {
                        (pair.0[$0] as? NSObject)?.isEqual(pair.1[$0]) != true
                    }.sorted()
                    if !keys.isEmpty {
                        if changed.count < 4 { changed.append("\(domain)[\(row)]:\(keys.joined(separator: ","))") }
                        missingPeerRouting = true
                        guard domain == "strips", row != index else { onlyMissingPeerRouting = false; continue }
                        for key in keys {
                            switch key {
                            case "output", "output_observation":
                                if !outputReadbackBecameUnavailable(row) {
                                    onlyMissingPeerRouting = false
                                }
                            case "input", "input_observation":
                                if !inputReadbackBecameUnavailable(row) { onlyMissingPeerRouting = false }
                            default: onlyMissingPeerRouting = false
                            }
                        }
                    }
                }
            }
            // This permits only another owned UI observation, never acceptance
            // of unknown fields. Every captured value must match on the reread.
            outputPeerReadbackUnavailable = missingPeerRouting && onlyMissingPeerRouting
            Log.info("Canonical output footprint fields changed: \(changed.joined(separator: ";"))", subsystem: "saga")
            return false
        }
        stage = "final_custody"
        guard permitted(),
              ownedNameEditor != nil || (outputRenewal.map { $0.permits(runtime: runtime, ownedPopup: popup,
                nativeOutputPopup: assignment == .noOutput) } ?? true),
              pair.strip.currentIndex(runtime: runtime) == index,
              case .success(.some(let finalDocument)) = AXLogicProElements.projectPickerDocumentRead(pair.strip.window, runtime: runtime),
              finalDocument.utf8.elementsEqual(document.utf8) else { return false }
        if let editor = ownedNameEditor {
            accepted = ExactTrackNameAdapter.coupledWriteFocusMatches(editor, runtime: runtime)
            return accepted
        }
        accepted = true
        return true
    }

    /// A prior owned popup can leave only an unchanged peer routing display
    /// offscreen before the next Bus-prerequisite pass begins. Re-expose that
    /// captured viewport under the existing project/target custody, then
    /// require the complete protected footprint again. This never accepts the
    /// missing display or creates new read/write authority.
    private func recoverOutputPeerReadability(
        pair: AccessibilityChannel.HeldSelectionAssociation.Pair,
        assignment: OutputAssignment
    ) async -> Bool {
        guard let task = outputTask,
              await exposeUnreadPeers(outputProof, restoring: outputOriginalMixerGeometry,
                reference: task.reference, track: task.pair.track) else { return false }
        return outputFootprintHeld(pair: pair, assignment: assignment)
    }

    // A Mixer-only receiver cannot participate in an Arrange selection walk.
    // Retain only the already selected source. The receiver still has to pass
    // the native-owner and checked Input reads below, without any rebinding.
    static func passiveSourceRoster(_ pair: AccessibilityChannel.HeldSelectionAssociation.Pair,
        proof: AccessibilityChannel.HeldSelectionAssociation?,
        receivers: [AXMixerStripBinding.Binding],
        associations: [AccessibilityChannel.HeldSelectionAssociation.Pair])
        -> AccessibilityChannel.OriginalHeaderSourceRenewal? {
        guard pair.source == "held_name_order", !receivers.isEmpty,
              receivers.allSatisfy({ receiver in
                  !associations.contains { $0.strip.matches(receiver) }
              }), let proof, proof.hasOriginalSourceFocus(pair.strip),
              CFEqual(proof.headers[proof.originalIndex], pair.track.header),
              let index = pair.strip.currentIndex(in: proof), proof.permitsRead() else { return nil }
        return .init(pair: pair, index: index, original: pair.strip, originalTrack: pair.track,
                     observation: proof, observedPairs: [pair])
    }

    /// Bus output or restoration needs current checked prerequisites, not capture-time
    /// captions. These read-only menus run before forward/inverse ownership is
    /// established; neither an input write nor receiver creation is authorized.
    private func busOutputInputsCurrent(
        inputFocus: AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope
    ) async -> Bool {
        guard let task = outputTask, !task.prerequisiteBuses.isEmpty else { return true }
        var stage = "captured_source", accepted = false
        defer {
            if !accepted, outputReadFailure == nil { outputReadFailure = ("bus_prerequisites", stage) }
            if !accepted { Log.info("Canonical Bus prerequisite refused at \(stage)", subsystem: "saga") }
        }
        let pair = outputPair ?? task.pair, runtime = pair.track.runtime
        stage = "entry_output_label_unavailable"
        guard let label = AXLogicProElements.outputSlotDestination(in: pair.strip.strip, runtime: runtime.ax),
              let assignment = OutputAssignment.observed(slotLabel: label) else { return false }
        stage = "entry_output_changed"
        guard assignment == task.before || (outputAttempted && assignment == task.desired) else { return false }
        if !outputFootprintHeld(pair: pair, assignment: assignment) {
            stage = "entry_peer_recovery"
            guard await recoverOutputPeerReadability(pair: pair, assignment: assignment) else { return false }
            outputReadFailure = nil
        }
        stage = "captured_source_input"
        guard let source = task.capture.channelStrips.first(where: {
            $0.physicalBinding?.matches(task.pair.strip) == true
        }), let own = source.inputObservation else { return false }
        // Resolve captured positive receiver owners before the source Input
        // popup can retire this census. These pairs bound only later optional
        // relationship discovery; current checked inputs still decide below.
        if outputRenewal?.observedPairs.isEmpty != false {
            stage = "receiver_header_observation"
            let current = outputPair ?? task.pair
            var receiverCandidates: [AXMixerStripBinding.Binding] = []
            var coveredBuses = Set<Int>()
            for row in task.capture.channelStrips {
                guard let slot = row.inputSlotBinding, !slot.owner.matches(task.pair.strip),
                      RoutingGraphPublication.classifyOutputLabel(slot.source).0 == .bus,
                      let bus = RoutingGraphPublication.classifyOutputLabel(slot.source).1,
                      task.prerequisiteBuses.contains(bus) else { continue }
                receiverCandidates.append(slot.owner)
                coveredBuses.insert(bus)
            }
            // A receiver with no Arrange header needs the original physical
            // input control. A retired one can only renew through its header.
            let requestedReceivers = task.prerequisiteBuses.allSatisfy { coveredBuses.contains($0) }
                ? receiverCandidates : nil
            let renewal: AccessibilityChannel.OriginalHeaderSourceRenewal
            if let requestedReceivers, let fresh = task.capture.freshPopulation,
               let held = Self.passiveSourceRoster(current, proof: outputProof,
                   receivers: requestedReceivers, associations: fresh.selectionAssociations) {
                renewal = held
                inputFocus.retainAssociation(held.observation)
            } else {
                let observed = await AccessibilityChannel.renewSourceThroughOriginalHeader(current, original: current.strip,
                    runtime: runtime, sourceDisposition: .survivingOriginal,
                    restoringMixerGeometry: outputOriginalMixerGeometry,
                    observingReadFocus: { inputFocus.retainAssociation($0) },
                    observingPeerStrips: requestedReceivers)
                guard let source = observed.source else { return false }
                renewal = source
            }
            guard renewal.permits(runtime: runtime) else { return false }
            outputPair = renewal.pair; outputRenewal = renewal; outputProof = renewal.observation
        }
        if Self.openedNoMenu(task.capture) {
            stage = "source_output_menu"
            let current = outputPair ?? task.pair
            let reading = await AXMixerStripBinding.$current.withValue(current.strip) {
                await AccessibilityChannel.getOutputObservation(runtime: runtime,
                    readingOriginalScope: outputProof, observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) })
            }
            if reading.assignment == assignment, outputRenewal?.permits(runtime: runtime) == true,
               outputMenuProvesInputs(task.prerequisiteBuses, capture: task.capture, captured: task.pair,
                   at: current, reading: reading) {
                accepted = true
                return true
            }
        }
        switch own.state {
        case .unreadable: return false
        case .noSlot:
            stage = "source_absence"
            guard AXLogicProElements.inputSlotRead(in: pair.strip.strip, runtime: runtime.ax).reading == .noSlot else { return false }
        case .observedSource:
            stage = "source_checked_baseline"
            let held = task.capture.freshPopulation?.checkedInputs.filter { $0.receiver.matches(task.pair.strip) } ?? []
            guard let expected = Self.proposedInput(source, held: held), case .physical = expected,
                  let original = source.inputSlotBinding else { return false }
            stage = "source_native_slot"
            let slot = AXLogicProElements.inputSlotRead(in: pair.strip.strip, runtime: runtime.ax)
            guard let control = slot.control, case .source(let label) = slot.reading,
                  label.utf8.elementsEqual(original.source.utf8) else { return false }
            let current = AXMixerInputSlotBinding(owner: pair.strip, control: control, source: label)
            let peerHeaders = outputRenewal.flatMap { renewal in
                renewal.observedPairs.isEmpty ? nil : renewal.observedPairs.map(\.track)
            }
            let read = await AXMixerStripBinding.$current.withValue(pair.strip) {
                await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                    await AccessibilityChannel.getCheckedInputObservation(runtime: runtime,
                        restoringMixerGeometry: outputOriginalMixerGeometry,
                        observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) },
                        observingRenewedFocus: { inputFocus.retainAssociation($0) },
                        observingPeerHeaders: peerHeaders, readingOriginalScope: outputProof)
                }
            }
            stage = "source_checked_read"
            guard read.inputAssignment == expected else {
                firstReceiverFailure = firstReceiverFailure ?? stage
                Log.info("Canonical Bus source checked input: \(read.result.message)", subsystem: "saga")
                Log.info("Canonical Bus input read: assignment_present=\(read.inputAssignment != nil),slot_present=\(read.inputSlot != nil),renewed=\(read.inputRenewal != nil)", subsystem: "saga")
                return false
            }
            if let renewal = read.inputRenewal {
                stage = "source_input_renewal"
                guard renewal.original.matches(pair.strip), renewal.originalTrack.matches(task.pair.track),
                      renewal.pair.track.matches(task.pair.track), renewal.permits(runtime: runtime),
                      let renewed = read.inputSlot, renewed.owner.matches(renewal.pair.strip),
                      renewed.source.utf8.elementsEqual(original.source.utf8) else { return false }
                outputPair = renewal.pair; outputRenewal = renewal; outputProof = renewal.observation
            } else {
                stage = "source_input_control"
                guard Self.checkedInputAgrees(read.inputSlot, with: current) else { return false }
            }
        }
        func follow(_ current: AccessibilityChannel.OriginalHeaderSourceRenewal) {
            guard current !== outputRenewal else { return }
            outputPair = current.pair; outputRenewal = current; outputProof = current.observation
        }
        for bus in task.prerequisiteBuses {
            // A checked input excursion can retire the full native census. Each
            // distinct Bus uses the latest actual original-header observation.
            guard var roster = outputRenewal?.current(runtime: runtime) else { return false }
            follow(roster)
            var receiverVerified = false
            for initialReceiver in roster.observedPairs {
                var receiver = initialReceiver
                var owner = receiver.strip
                guard !receiver.track.matches(task.pair.track),
                      roster.observedPairs.filter({ $0.strip.matches(owner) }).count == 1 else { continue }
                stage = "receiver_owner"
                guard owner.currentIndex(runtime: runtime) != nil else { return false }
                let current = AXLogicProElements.inputSlotRead(in: owner.strip, runtime: runtime.ax)
                guard case .source(let label) = current.reading, let control = current.control,
                      RoutingGraphPublication.classifyOutputLabel(label).0 == .bus,
                      RoutingGraphPublication.classifyOutputLabel(label).1 == bus else { continue }
                var slot = AXMixerInputSlotBinding(owner: owner, control: control, source: label)
                // Capture the exact focused selected-header pair before this
                // Input popup. If Logic later replaces every strip while leaving
                // that AX focus retired, this immutable relationship is the only
                // permitted one-shot focus handoff; it grants no source identity.
                let focusBaseline = roster.focusedOriginalHeaderBaseline(runtime: runtime)
                var read = await AXMixerStripBinding.$current.withValue(owner) {
                    await AXMixerStripBinding.$outputAssociation.withValue(receiver) {
                        await AccessibilityChannel.getInputBusObservation(runtime: runtime, requiringOriginalInputControl: slot,
                            restoringMixerGeometry: outputOriginalMixerGeometry,
                            observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) },
                            observingRenewedFocus: { inputFocus.retainAssociation($0) },
                            observingPeerHeaders: roster.observedPairs.map(\.track),
                            readingOriginalScope: outputProof)
                    }
                }
                stage = "receiver_checked_read"
                func finishReceiverRead() async -> Bool {
                    guard read.assignment == .bus(bus) else {
                        Log.info("Canonical Bus receiver read: assignment_present=\(read.assignment != nil),slot_present=\(read.inputSlot != nil),renewed=\(read.inputRenewal != nil)", subsystem: "saga")
                        return false
                    }
                    if let renewal = read.inputRenewal {
                        stage = "receiver_original_header_renewal"
                        guard renewal.original.matches(owner), renewal.originalTrack.matches(receiver.track),
                              read.inputSlot?.owner.matches(renewal.pair.strip) == true,
                              let primary = renewal.sourceForOriginalHeader(task.pair, runtime: runtime) else {
                            return false
                        }
                        outputPair = primary.pair; outputRenewal = primary; outputProof = primary.observation
                    } else {
                        guard Self.checkedInputAgrees(read.inputSlot, with: slot),
                              owner.currentIndex(runtime: runtime) != nil else { return false }
                    }
                    stage = "final_project"
                    return await projectIsCurrent(allowPendingCancellation: true)
                }
                if read.assignment != .bus(bus) {
                    // Logic can publish the receiver popup's delayed full-census redraw while the
                    // reader is renewing through its original header. Retry only when that exact
                    // read retired the entire held source/receiver census; partial retirement,
                    // transient unreadability, or a changed receiver remains a hard refusal. The
                    // retry obtains a new complete source and
                    // peer roster, then re-proves every output/input fact from their native controls.
                    let priorSource = outputPair ?? task.pair
                    // The surrounding checked-input Help guard has correctly
                    // latched because its held census retired. This one bounded
                    // retry gets a fresh guard tied only to the unchanged owned
                    // operation gate; its handoff and every following native
                    // source/receiver read independently re-prove UI custody.
                    let recoveryHelp = AXHelpers.HelpReadGuard(allowHelpReads: true, stop: {
                        (try? SessionPopulationObservation.requireOwnedAcquisition()) == nil
                    })
                    let recovered = await AXHelpers.HelpReadGuard.$current.withValue(recoveryHelp) {
                        let sourceRetired = priorSource.strip.currentIndex(runtime: runtime) == nil
                        let receiverRetired = owner.currentIndex(runtime: runtime) == nil
                        guard sourceRetired, receiverRetired, let focusBaseline else {
                            Log.info("Canonical Bus receiver read: assignment_present=\(read.assignment != nil),slot_present=\(read.inputSlot != nil),renewed=\(read.inputRenewal != nil)", subsystem: "saga")
                            return false
                        }
                        stage = "receiver_census_project"
                        guard await projectIsCurrent(allowPendingCancellation: true) else { return false }
                        let observed = await AccessibilityChannel.renewSourceThroughOriginalHeader(
                            priorSource, original: priorSource.strip, runtime: runtime,
                            selectedHeaderRequired: true,
                            sourceDisposition: .retiredOriginal,
                            restoringMixerGeometry: outputOriginalMixerGeometry,
                            observingReadFocus: { inputFocus.retainAssociation($0) },
                            observingPeerHeaders: roster.observedPairs.map(\.track),
                            recoveringRetiredFocusFrom: focusBaseline)
                        stage = "receiver_census_source_renewal"
                        guard let renewedSource = observed.source,
                              renewedSource.permits(runtime: runtime) else {
                            Log.info("Canonical Bus receiver census renewal: source_present=\(observed.source != nil),restoration=\(observed.effects.restoration),source_retired=\(sourceRetired),receiver_retired=\(receiverRetired)", subsystem: "saga")
                            return false
                        }
                        stage = "receiver_census_output_readback"
                        guard let renewedLabel = AXLogicProElements.outputSlotDestination(
                            in: renewedSource.pair.strip.strip, runtime: runtime.ax),
                              OutputAssignment.observed(slotLabel: renewedLabel) == assignment else {
                            return false
                        }
                        stage = "receiver_census_final_project"
                        guard await projectIsCurrent(allowPendingCancellation: true) else { return false }
                        outputPair = renewedSource.pair
                        outputRenewal = renewedSource
                        outputProof = renewedSource.observation
                        stage = "receiver_census_footprint"
                        guard outputFootprintHeld(pair: renewedSource.pair, assignment: assignment) else {
                            return false
                        }

                        stage = "receiver_census_peer"
                        let renewedReceivers = renewedSource.observedPairs.filter {
                            $0.track.matches(receiver.track)
                        }
                        guard renewedReceivers.count == 1, let renewedReceiver = renewedReceivers.first,
                              renewedSource.observedPairs.filter({ $0.strip.matches(renewedReceiver.strip) }).count == 1,
                              renewedReceiver.strip.currentIndex(runtime: runtime) != nil else { return false }
                        receiver = renewedReceiver
                        owner = renewedReceiver.strip
                        stage = "receiver_census_input_slot"
                        let renewedInput = AXLogicProElements.inputSlotRead(in: owner.strip, runtime: runtime.ax)
                        guard case .source(let renewedInputLabel) = renewedInput.reading,
                              let renewedInputControl = renewedInput.control,
                              RoutingGraphPublication.classifyOutputLabel(renewedInputLabel) == (.bus, bus) else {
                            return false
                        }
                        slot = AXMixerInputSlotBinding(
                            owner: owner, control: renewedInputControl, source: renewedInputLabel)
                        roster = renewedSource
                        stage = "receiver_census_retry_checked_read"
                        read = await AXMixerStripBinding.$current.withValue(owner) {
                            await AXMixerStripBinding.$outputAssociation.withValue(receiver) {
                                await AccessibilityChannel.getInputBusObservation(
                                    runtime: runtime, requiringOriginalInputControl: slot,
                                    restoringMixerGeometry: outputOriginalMixerGeometry,
                                    observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) },
                                    observingRenewedFocus: { inputFocus.retainAssociation($0) },
                                    observingPeerHeaders: roster.observedPairs.map(\.track),
                                    readingOriginalScope: renewedSource.observation)
                            }
                        }
                        return await finishReceiverRead()
                    }
                    guard recovered else { return false }
                    receiverVerified = true
                    break
                }
                guard await finishReceiverRead() else { return false }
                receiverVerified = true
                break
            }
            // Mixer-only returns have no original Arrange header to renew.
            // Only the still-live native control can prove the checked input.
            if !receiverVerified {
                let slots = task.capture.channelStrips.compactMap(\.inputSlotBinding).filter { slot in
                    !slot.owner.matches(task.pair.strip) && AuxBus.number(slot.source) == bus
                }.map { AXMixerInputSlotBinding(owner: roster.observation.successor(of: $0.owner),
                                                control: $0.control, source: $0.source) }
                guard slots.count == 1, let slot = slots.first,
                      !roster.observedPairs.contains(where: { $0.strip.matches(slot.owner) }),
                      slot.owner.currentIndex(runtime: runtime) != nil, roster.permits(runtime: runtime)
                else { stage = "no_retained_receiver"; return false }
                stage = "mixer_only_receiver_checked_read"
                let scope = roster.observation
                let live = AXLogicProElements.inputSlotRead(in: slot.owner.strip, runtime: runtime.ax)
                guard case .source(let source) = live.reading, source.utf8.elementsEqual(slot.source.utf8),
                      let control = live.control else {
                    stage = "receiver_live_slot"
                    firstReceiverFailure = firstReceiverFailure ?? stage
                    Log.info("Mixer-only receiver bus=\(bus) reading=\(live.reading) control=\(live.control != nil)", subsystem: "saga")
                    return false
                }
                let current = AXMixerInputSlotBinding(owner: slot.owner, control: control, source: source)
                let read = await AXMixerStripBinding.$current.withValue(slot.owner) {
                    await AXMixerStripBinding.$outputAssociation.withValue(nil) {
                        await AccessibilityChannel.getInputBusObservation(runtime: runtime,
                            requiringOriginalInputControl: current, restoringMixerGeometry: outputOriginalMixerGeometry,
                            observingPopupFocus: { inputFocus.retainRoutingPopupFocus($0) },
                            readingOriginalScope: scope)
                    }
                }
                // A second preflight may only see the focus left by a failed
                // popup. Preserve the original deciding read until success.
                func receiverFailure(_ reason: String) -> Bool {
                    let detail = decodedJSONObject(read.result.message) ?? [:]
                    let readings = ["error", "hint", "what_was_observed", "focus_restoration",
                                    "popup_menu_state"].compactMap { detail[$0] as? String }
                    Log.info("Mixer-only receiver bus=\(bus) failed at \(reason) readings=\(readings)", subsystem: "saga")
                    firstReceiverFailure = firstReceiverFailure ?? reason
                    return false
                }
                guard read.assignment == .bus(bus) else { return receiverFailure("receiver_checkmark") }
                // The menu may have made Logic draw every strip again: renew the source first,
                // then look for the receiver at its place in the same proved census.
                guard let renewed = roster.current(runtime: runtime) else { return receiverFailure("receiver_source_custody") }
                roster = renewed
                follow(renewed)
                let owner = scope.successor(of: slot.owner)
                guard Self.checkedInputAgrees(read.inputSlot, with: .init(owner: owner, control: slot.control,
                    source: slot.source)) else { return receiverFailure("receiver_slot") }
                guard owner.currentIndex(runtime: runtime) != nil else { return receiverFailure("receiver_owner") }
                guard await projectIsCurrent(allowPendingCancellation: true) else { return receiverFailure("receiver_project") }
            }
        }
        accepted = true
        return true
    }

    /// A retained prerequisite receipt identifies the owned native path; it
    /// does not freeze either Input menu's checked item. The writer's checked
    /// effect-retention receipt may bridge only the immediately following Saga
    /// after-state read. Compensation ownership and every inverse writer both
    /// reopen the menus, so a caption-preserving Input change cannot authorize
    /// output.
    private func recheckOutputBusPrerequisites() async -> Bool {
        checkedOutputPrerequisites = nil
        let inputFocus = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
        guard await AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: true, stop: { [self] in
            !inputFocus.permits() && outputProof?.permitsRead() != true
        }), operation: { [self] in await busOutputInputsCurrent(inputFocus: inputFocus) }) else { return false }

        // A checked Input popup may close successfully while making an
        // unrelated peer's routing caption offscreen. Restore the first
        // captured viewport when necessary, then always reacquire the Output
        // checkmark after this exact Input check. A matching slot caption is
        // never permission to reuse the earlier popup evidence.
        guard let task = outputTask else { return false }
        let pair = outputPair ?? task.pair
        let runtime = pair.track.runtime
        guard let label = AXLogicProElements.outputSlotDestination(in: pair.strip.strip, runtime: runtime.ax),
              let assignment = OutputAssignment.observed(slotLabel: label),
              assignment == task.before || (outputAttempted && assignment == task.desired) else { return false }
        if !outputFootprintHeld(pair: pair, assignment: assignment) {
            guard await recoverOutputPeerReadability(pair: pair, assignment: assignment) else { return false }
        }
        let checked = await AXMixerStripBinding.$current.withValue(pair.strip) {
            await AccessibilityChannel.getOutputObservation(runtime: runtime, readingOriginalScope: outputProof)
        }
        return checked.assignment == assignment
            && outputFootprintHeld(pair: pair, assignment: assignment)
    }

    /// A write can redraw the source. Its renewal needs one reciprocal challenge and the
    /// receivers already observed, not a walk over every header: Mixer order is not track
    /// order, so such a walk ends at the first strip that belongs to another header.
    private func outputPeerHeaders(_ pair: AccessibilityChannel.HeldSelectionAssociation.Pair) -> [AXTrackBinding.Binding] {
        [pair.track] + (outputRenewal?.observedPairs.map(\.track).filter { !$0.matches(pair.track) } ?? [])
    }

    private func outputReading() async -> OutputAssignment? {
        var stage = "project_custody", accepted = false
        outputReadFailure = nil
        defer {
            if accepted { outputReadFailure = nil; firstReceiverFailure = nil }
            else if outputReadFailure == nil { outputReadFailure = ("output_before_state", stage) }
            if !accepted, outputTask != nil {
                Log.info("Canonical Bus output reading refused at \(stage)", subsystem: "saga")
            }
        }
        guard let task = nameFootprintTask, await projectIsCurrent(allowPendingCancellation: true) else { return nil }
        stage = "track_reference_mismatch"
        guard let target = await registry.resolve(task.reference), target.kind == .track,
              target.physicalTrack?.matches(task.pair.track) == true else { return nil }
        var pair = outputPair ?? task.pair
        let runtime = pair.track.runtime
        stage = "initial_native_proof"
        guard let proof = heldOutputProof(pair) else { return nil }
        outputProof = proof
        if !outputGeometrySampled, outputTask?.prerequisiteBuses.isEmpty == false, changedNameGoals.isEmpty {
            // Earlier owned input excursions may move the custom Mixer canvas.
            // Its first native geometry remains the restoration duty, never a
            // peer identity or a later replacement baseline. An unread first
            // sample stays unavailable rather than being retried after a move.
            outputGeometrySampled = true
            outputOriginalMixerGeometry = proof.observedMixerViewportGeometry()
            if let first = outputOriginalMixerGeometry?.frames.first {
                Log.info("Canonical output restoration baseline retained: first_x=\(first.minX)", subsystem: "saga")
            }
        }
        let originalMixerGeometry = outputOriginalMixerGeometry
        if let outputTask, !outputTask.prerequisiteBuses.isEmpty {
            stage = "input_prerequisites"
            let inputFocus = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
            guard await AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: true, stop: { [self] in
                // The reader publishes only its exact owned search path and
                // clears it on exit. Check that temporary custody before an
                // original-focus proof that irreversibly records focus loss.
                !inputFocus.permits() && outputProof?.permitsRead() != true
            }), operation: { [self] in await busOutputInputsCurrent(inputFocus: inputFocus) }) else { return nil }
            // The input reader may legitimately renew this original header's
            // source. Its receipt is not a replacement for fresh native proof.
            pair = outputPair ?? task.pair
            stage = "native_proof_after_inputs"
            guard let renewedProof = heldOutputProof(pair) else { return nil }
            outputProof = renewedProof
        }
        stage = "checked_output_and_footprint"
        let reading = await AXMixerStripBinding.$current.withValue(pair.strip) {
            await AccessibilityChannel.getOutputObservation(runtime: runtime, readingOriginalScope: outputProof)
        }
        guard let assignment = reading.assignment else {
            let details = decodedJSONObject(reading.result.message)
            outputReadFailure = ("checked_output_menu", details?["hint"] as? String ?? "checkmark_unavailable")
            return nil
        }
        stage = "checked_output_endpoint_mismatch"
        guard assignment == task.before || (outputAttempted && assignment == task.desired) else { return nil }
        if !outputFootprintHeld(pair: pair, assignment: assignment,
            taskOverride: allocationSend == nil ? nil : task, ownedSendChange: allocationSend) {
            stage = "unavailable_peer_recovery"
            guard await exposeUnreadPeers(outputProof, restoring: originalMixerGeometry,
                reference: task.reference, track: task.pair.track) else { return nil }
            // Recovery is another causal UI excursion. Its refreshed captions
            // cannot authenticate the checkmark sampled before that excursion.
            outputReadFailure = nil
            stage = "checked_output_after_recovery"
            let recoveredReading = await AXMixerStripBinding.$current.withValue(pair.strip) {
                await AccessibilityChannel.getOutputObservation(runtime: runtime, readingOriginalScope: outputProof)
            }
            guard recoveredReading.assignment == assignment,
                  outputFootprintHeld(pair: pair, assignment: assignment) else { return nil }
        }
        stage = "final_project_custody"
        guard await projectIsCurrent(allowPendingCancellation: true) else { return nil }
        accepted = true
        return assignment
    }

    private func retainedOutputReading(_ retained: CheckedOutputEffect) async -> OutputAssignment? {
        guard let task = outputTask,
              retained.assignment == retained.effect.after,
              retained.effect.original.track.matches(task.pair.track),
              retained.effect.current.track.matches(task.pair.track),
              await projectIsCurrent(allowPendingCancellation: true) else { return nil }
        if outputInverseConsumed {
            // Effect retention has just reopened this exact Output popup after
            // the verified inverse scalar. Carry that checked effect across only
            // the immediately following Saga compensation read; the ownership
            // comparison and inverse writer have already kept their separate
            // fresh Bus-prerequisite checks.
            guard retained.effect.permits(runtime: retained.effect.current.track.runtime),
                  let proof = outputProof, proof.permitsRead(),
                  outputPair?.strip.matches(retained.effect.current.strip) == true,
                  outputRenewal.map({ $0.pair.strip.matches(retained.effect.current.strip)
                      && $0.permits(runtime: retained.effect.current.track.runtime) })
                      ?? retained.effect.current.strip.matches(retained.effect.original.strip),
                  outputFootprintHeld(pair: retained.effect.current,
                    assignment: retained.assignment) else { return nil }
            return retained.assignment
        }
        if !task.prerequisiteBuses.isEmpty, !outputInverseConsumed {
            if let receipt = checkedOutputPrerequisites,
               sameCheckedOutputEffect(receipt.retained, retained) {
                // Effect retention already reopened every checked Input before
                // publishing State A. The Saga's immediately following after-state
                // read may reuse that exact renewed receipt. Once that read sets
                // `outputApplied`, compensation's ownership comparison reopens
                // every source/receiver menu, and `performOutput` does so again at
                // the inverse leaf boundary before any destination press. This
                // removes one duplicate post-write popup cycle without weakening
                // either inverse-authority check.
                let runtime = receipt.pair.track.runtime
                guard receipt.pair.track.matches(task.pair.track),
                      let currentPair = outputPair, sameOutputPair(currentPair, receipt.pair),
                      let currentRenewal = outputRenewal,
                      sameOutputRenewal(currentRenewal, receipt.renewal),
                      let currentProof = outputProof, currentProof === receipt.proof,
                      receipt.renewal.permits(runtime: runtime), receipt.proof.permitsRead()
                else { return nil }
                if outputApplied {
                    guard await recheckOutputBusPrerequisites() else { return nil }
                }
                guard
                      let checkedPair = outputPair,
                      let checkedRenewal = outputRenewal,
                      let checkedProof = outputProof,
                      sameOutputPair(checkedRenewal.pair, checkedPair),
                      checkedRenewal.permits(runtime: checkedPair.track.runtime),
                      checkedProof.permitsRead(),
                      let label = AXLogicProElements.outputSlotDestination(
                        in: checkedPair.strip.strip, runtime: checkedPair.track.runtime.ax),
                      OutputAssignment.observed(slotLabel: label) == retained.assignment,
                      outputFootprintHeld(pair: checkedPair,
                        assignment: retained.assignment) else { return nil }
                checkedOutputPrerequisites = .init(retained: retained, pair: checkedPair,
                    renewal: checkedRenewal, proof: checkedProof)
                return retained.assignment
            }
            guard retained.effect.permits(runtime: retained.effect.current.track.runtime),
                  let proof = outputProof, proof.permitsRead(),
                  outputPair?.strip.matches(retained.effect.current.strip) == true,
                  outputRenewal.map({ $0.pair.strip.matches(retained.effect.current.strip)
                      && $0.permits(runtime: retained.effect.current.track.runtime) })
                      ?? retained.effect.current.strip.matches(retained.effect.original.strip) else { return nil }
            // The output effect does not itself freeze its Bus-input
            // dependencies. Check every source/receiver menu after the
            // scalar before retaining the one immediate compensation read.
            guard await recheckOutputBusPrerequisites() else { return nil }
            let checkedPair = outputPair ?? task.pair
            guard let label = AXLogicProElements.outputSlotDestination(
                    in: checkedPair.strip.strip, runtime: checkedPair.track.runtime.ax),
                  OutputAssignment.observed(slotLabel: label) == retained.assignment else { return nil }
            if !outputFootprintHeld(pair: checkedPair, assignment: retained.assignment) {
                guard await exposeUnreadPeers(outputProof, restoring: outputOriginalMixerGeometry,
                    reference: task.reference, track: task.pair.track) else { return nil }
                // Scroll To is a new causal UI excursion. The scalar's earlier
                // checkmark cannot cross it; reacquire that one leaf only after
                // the original viewport and protected peers are readable again.
                let recovered = await AXMixerStripBinding.$current.withValue(checkedPair.strip) {
                    await AccessibilityChannel.getOutputObservation(runtime: checkedPair.track.runtime, readingOriginalScope: outputProof)
                }
                guard recovered.assignment == retained.assignment,
                      outputFootprintHeld(pair: checkedPair,
                        assignment: retained.assignment) else { return nil }
            }
            guard let renewal = outputRenewal, let proof = outputProof,
                  sameOutputPair(renewal.pair, checkedPair),
                  renewal.permits(runtime: checkedPair.track.runtime), proof.permitsRead() else { return nil }
            checkedOutputPrerequisites = .init(retained: retained, pair: checkedPair,
                renewal: renewal, proof: proof)
        } else {
            guard retained.effect.permits(runtime: retained.effect.current.track.runtime),
                  let proof = outputProof, proof.permitsRead(),
                  outputPair?.strip.matches(retained.effect.current.strip) == true,
                  outputRenewal.map({ $0.pair.strip.matches(retained.effect.current.strip)
                      && $0.permits(runtime: retained.effect.current.track.runtime) })
                      ?? retained.effect.current.strip.matches(retained.effect.original.strip) else { return nil }
            // A typed scalar receipt does not excuse a changed peer scalar,
            // plug-in, Send, Input, name, project or population after return.
            guard outputFootprintHeld(pair: retained.effect.current,
                    assignment: retained.assignment) else { return nil }
            // The slot caption is not the checked destination. Physical and
            // Stereo outputs need the same fresh popup decision as Bus-backed
            // outputs before a retained inverse may cross its write boundary.
            let checked = await AXMixerStripBinding.$current.withValue(retained.effect.current.strip) {
                await AccessibilityChannel.getOutputObservation(
                    runtime: retained.effect.current.track.runtime, readingOriginalScope: proof)
            }
            guard checked.assignment == retained.assignment,
                  outputFootprintHeld(pair: retained.effect.current,
                    assignment: retained.assignment),
                  proof.permitsRead(),
                  await projectIsCurrent(allowPendingCancellation: true) else { return nil }
        }
        return retained.assignment
    }

    private func sameOutputPair(_ lhs: AccessibilityChannel.HeldSelectionAssociation.Pair,
                                _ rhs: AccessibilityChannel.HeldSelectionAssociation.Pair) -> Bool {
        lhs.track.matches(rhs.track) && lhs.strip.matches(rhs.strip)
            && lhs.source.utf8.elementsEqual(rhs.source.utf8)
    }

    private func sameOutputRenewal(_ lhs: AccessibilityChannel.OriginalHeaderSourceRenewal,
                                   _ rhs: AccessibilityChannel.OriginalHeaderSourceRenewal) -> Bool {
        lhs.index == rhs.index && sameOutputPair(lhs.pair, rhs.pair)
            && lhs.original.matches(rhs.original) && lhs.originalTrack.matches(rhs.originalTrack)
            && lhs.observation === rhs.observation
            && lhs.observedPairs.count == rhs.observedPairs.count
            && zip(lhs.observedPairs, rhs.observedPairs).allSatisfy { sameOutputPair($0, $1) }
    }

    private func sameCheckedOutputEffect(_ lhs: CheckedOutputEffect, _ rhs: CheckedOutputEffect) -> Bool {
        lhs.sampledAt == rhs.sampledAt && lhs.assignment == rhs.assignment
            && lhs.effect.before == rhs.effect.before && lhs.effect.after == rhs.effect.after
            && lhs.effect.original.track.matches(rhs.effect.original.track)
            && lhs.effect.original.strip.matches(rhs.effect.original.strip)
            && lhs.effect.current.track.matches(rhs.effect.current.track)
            && lhs.effect.current.strip.matches(rhs.effect.current.strip)
            && CFEqual(lhs.effect.control, rhs.effect.control)
            && lhs.effect.population.count == rhs.effect.population.count
            && zip(lhs.effect.population, rhs.effect.population).allSatisfy { CFEqual($0, $1) }
    }

    private func readOutputState(
        _ step: SagaStep,
        allowingRetainedEffect: Bool = true
    ) async -> ObservedState? {
        guard supports(step), let task = outputTask else {
            outputReadFailure = ("output_before_state", "unsupported_step")
            return nil
        }
        let assignment: OutputAssignment
        let sampledAt: String
        let retained = allowingRetainedEffect
            ? (outputInverseConsumed ? checkedRestoredOutputEffect : checkedOutputEffect)
            : nil
        if let bus = task.creationBus, outputAttempted {
            guard let current = await allocationReading(task, bus: bus) else { return nil }
            assignment = current
            sampledAt = ISO8601DateFormatter.cacheFormatter.string(from: Date())
        } else if let retained, let current = await retainedOutputReading(retained) {
            assignment = current
            sampledAt = retained.sampledAt
        } else {
            guard let current = await outputReading() else { return nil }
            assignment = current
            sampledAt = ISO8601DateFormatter.cacheFormatter.string(from: Date())
        }
        if changedNameGoals.isEmpty || task.creationBus != nil {
            // The existing Saga's independent readback establishes whether our
            // attempted output is applied; a scalar acknowledgement does not.
            outputApplied = outputAttempted && assignment == task.desired
        }
        let evidence = SagaReadEvidence(readSource: .axOutputMenuCheckmark, provenance: .liveIndependent,
            trackIndex: task.pair.track.currentIndex(), projectReference: projectRef.rawValue, field: "output",
            observed: .string(assignment.token), sampledAt: sampledAt)
        return .init(read: evidence)
    }

    /// Finish the scalar's typed native effect with a post-write protected-
    /// footprint census. Forward Bus output uses its immediately following
    /// prerequisite check as the Saga receipt. Every other effect, including a
    /// restored inverse, must independently reopen Output before the receipt can
    /// cross into the Saga read. The inverse writer still performs its own full
    /// deciding footprint check.
    private func retainCheckedOutputEffect(
        _ effect: AccessibilityChannel.ChangedOutputObservation,
        assignment: OutputAssignment,
        restored: Bool
    ) async -> Bool {
        let pair = effect.current, runtime = pair.track.runtime
        guard effect.after == assignment, effect.permits(runtime: runtime) else { return false }
        outputPair = pair
        if let renewal = effect.renewal {
            outputRenewal = renewal
            outputProof = renewal.observation
        } else if outputProof?.permitsRead() != true {
            guard let proof = heldOutputProof(pair) else { return false }
            outputProof = proof
        }
        let forwardBusReceiptChecksOutput = !restored
            && outputTask?.prerequisiteBuses.isEmpty == false
        var checkedAt: String?
        if !forwardBusReceiptChecksOutput {
            let checked = await AXMixerStripBinding.$current.withValue(pair.strip) {
                await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                    await AccessibilityChannel.getOutputObservation(runtime: runtime, readingOriginalScope: outputProof)
                }
            }
            guard checked.assignment == assignment else { return false }
            checkedAt = ISO8601DateFormatter.cacheFormatter.string(from: Date())
        }
        guard outputFootprintHeld(pair: pair, assignment: assignment),
              effect.permits(runtime: runtime),
              outputProof?.permitsRead() == true,
              await projectIsCurrent(allowPendingCancellation: true) else { return false }
        let retained: CheckedOutputEffect
        if restored {
            // The scalar's State A proves only its slot-caption readback. The
            // popup above supplies the distinct checked-destination receipt;
            // State B never reaches this branch.
            guard let checkedAt else { return false }
            retained = CheckedOutputEffect(effect: effect, assignment: assignment,
                sampledAt: checkedAt)
        } else if forwardBusReceiptChecksOutput {
            // Complete the post-write Bus checks before the child writer publishes
            // State A. A public cancellation can arrive as soon as that result is
            // visible. This exact check ends with its own Output-popup read, so it
            // is also the retained checked effect; opening the same Output popup
            // immediately before it would add latency without adding authority.
            let candidate = CheckedOutputEffect(effect: effect, assignment: assignment,
                sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
            guard await retainedOutputReading(candidate) == assignment,
                  let receipt = checkedOutputPrerequisites,
                  sameCheckedOutputEffect(receipt.retained, candidate)
            else { return false }
            // `candidate` is internal authority only. Publish a timestamp sampled
            // after the Bus scan's surviving Output-popup read, then carry the
            // exact same renewed prerequisite receipt into the Saga readback.
            retained = CheckedOutputEffect(effect: effect, assignment: assignment,
                sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
            checkedOutputPrerequisites = .init(retained: retained, pair: receipt.pair,
                renewal: receipt.renewal, proof: receipt.proof)
        } else {
            retained = CheckedOutputEffect(effect: effect, assignment: assignment,
                sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
        }
        if restored { checkedRestoredOutputEffect = retained }
        else { checkedOutputEffect = retained }
        return true
    }

    func consumeOutputRefresh(_ step: SagaStep) -> Bool {
        guard supports(step), step.operationID == .mixerSetOutputVerified,
              outputRefreshPerformed else { return false }
        outputRefreshPerformed = false
        return true
    }

    // The Saga owns the mutation gate. The Aux journal entry is the same receipt
    // used by standalone removal, including its eviction and consumer checks.
    private var allocationSend: AccessibilityChannel.ChangedSendObservation?

    func retainSendBeforeAllocation(_ change: AccessibilityChannel.ChangedSendObservation) -> Bool {
        guard let output = outputTask, output.creationBus != nil else { return true }
        // The Send write retired the captured strip; its renewal continues the held source.
        guard let send = sendTask, !outputAttempted, change.checkedBefore == send.before,
              change.checkedAfter == send.desired, change.control.ordinal == send.ordinal,
              Self.continuedSource(outputPair ?? output.pair, by: change.source) != nil,
              change.permits(runtime: output.pair.track.runtime),
              AccessibilityChannel.ChangedSendObservation.protectedSlots(change.footprint, ordinal: send.ordinal)
                == AccessibilityChannel.ChangedSendObservation.protectedSlots(send.footprint, ordinal: send.ordinal)
        else { return false }
        allocationSend = change
        return true
    }

    var allocationSendBus: Int? {
        guard case .bus(let bus)? = allocationSend?.checkedAfter else { return nil }
        return bus
    }

    private var allocationRestored = false
    private var unreadAllocationPeers = Set<Int>()

    func recordUnreadPeers(_ indices: [Int]) {
        unreadAllocationPeers.formUnion(indices)
    }

    private var allocationProject: TargetReference?
    private var allocationTrack: TargetReference?

    // ensure/remove normally retire stale references in MixerDispatcher. Here
    // we call the native adapter inside the Saga gate, so retire them here too.
    // Only the original header, at its verified index and name, can continue.
    private func renewAllocation(_ task: OutputTask, from prior: TargetRegistrySnapshot) async -> Bool {
        let snapshot = await registry.currentSnapshot
        let binding = task.pair.track
        guard snapshot.projectEpoch == registryProjectEpoch, prior.projectEpoch == registryProjectEpoch,
              snapshot.topologyGeneration == prior.topologyGeneration + 1,
              let index = binding.currentIndex(),
              var row = task.capture.tracks.first(where: { $0.id == index }),
              row.physicalBinding?.matches(binding) == true,
              case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: binding.header,
                  runtime: binding.runtime.ax), name.utf8.elementsEqual((changedNameGoals.first?.name ?? row.name).utf8),
              AccessibilityChannel.document(of: binding.window, runtime: binding.runtime) == document,
              await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
              let path = task.capture.project.filePath, await cache.getProject().filePath == path,
              case .issued(let project) = await ProjectReferenceIssuance.issue(cached: task.capture.project,
                  registry: registry, snapshot: snapshot) else { return false }
        row.name = name
        guard let issued = await TrackReferenceIssuance.issue(for: [row], registry: registry, snapshot: snapshot),
              let track = issued.byTrackIndex[index], await registry.currentSnapshot == snapshot,
              binding.currentIndex() == index else { return false }
        allocationProject = project
        allocationTrack = track
        return true
    }

    static func auxKey(id: String, digest: String, key: String) -> String {
        "auxbus_" + AuxBus.digest(Data("\(id.utf8.count):\(id)\(digest):\(key)".utf8))
    }

    private var allocationKey: String? {
        guard let id = plan.canonicalPlanID, let digest = plan.canonicalDigest else { return nil }
        return Self.auxKey(id: id, digest: digest, key: plan.idempotencyKey)
    }

    static func preservedAllocationRow(_ row: ChannelStripState, _ live: ChannelStripState) -> Bool {
        guard row.volumeReadback != nil, row.volumeReadback == live.volumeReadback,
              row.panReadback != nil, row.panReadback == live.panReadback,
              row.pluginsFullyObserved == true, live.pluginsFullyObserved == true,
              row.plugins.count == live.plugins.count,
              let before = row.sendEvidence, before.isComplete,
              let after = live.sendEvidence, after.isComplete,
              before.clusters == after.clusters,
              before.slots.filter({ $0.state != .observedEmpty }) == after.slots.filter({ $0.state != .observedEmpty })
        else { return false }
        return zip(row.plugins, live.plugins).allSatisfy { old, new in
            old.index == new.index && old.name.utf8.elementsEqual(new.name.utf8) && old.isBypassed == new.isBypassed
        }
    }

    func allocationHeld(_ elements: [AXUIElement], inserted: Int?, original: Bool,
                        peers: AccessibilityChannel.AuxPeers = .init()) -> Bool {
        guard let task = outputTask, task.creationBus != nil else { return false }
        let rows = task.capture.channelStrips
        let mapped = elements.indices.filter { $0 != inserted }.map { elements[$0] }
        guard mapped.count == rows.count,
              let sampled = AccessibilityChannel.readChannelStrips(from: mapped, runtime: task.pair.track.runtime,
                  window: task.pair.strip.window, mixer: task.pair.strip.mixer, readingScalarHelp: false,
                  stoppingWhen: { !OperationTraceContext.canPrepareMenu }), sampled.count == rows.count else { return false }
        // An earlier verified step of this plan may have drawn the source again.
        let source = (outputPair ?? task.pair).strip.strip
        // Positions and reasons only, no names.
        func differs(_ row: Int, _ why: String) -> Bool {
            Log.info("Approved allocation: strip \(row) of \(rows.count) differs in \(why), inserted=\(inserted ?? -1), original=\(original)", subsystem: "saga")
            return false
        }
        return rows.indices.allSatisfy { i in
            guard let owner = rows[i].physicalBinding,
                  !original || CFEqual(owner.matches(task.pair.strip) ? source : owner.strip, mapped[i])
            else { return differs(i, "identity") }
            let expectedName: String?
            if owner.matches(task.pair.strip), let goal = changedNameGoals.first {
                guard let proof = nameExecutions[goal.reference]?.inverse,
                      let effect = ExactTrackNameAdapter.recordedNameEffect(proof),
                      effect.trackName.utf8.elementsEqual(goal.name.utf8) else { return differs(i, "name effect") }
                expectedName = effect.stripName
            } else { expectedName = rows[i].name }
            guard let name = expectedName, sampled[i].name?.utf8.elementsEqual(name.utf8) == true
            else { return differs(i, "name") }
            var expected = rows[i]
            let position = i + (inserted.map { $0 <= i } == true ? 1 : 0)
            if !original, !owner.matches(task.pair.strip), let peer = peers.rows[position],
               CFEqual(peer.element, mapped[i]), sampled[i].inputObservation?.state == .unreadable,
               let label = sampled[i].outputObservation?.destination,
               AXLocalePolicy.outputPopupOutputSubmenuTitle.matches(label, mode: .exact) {
                return Self.preservedAllocationRow(expected, sampled[i]) || differs(i, "levels, plug-ins or sends of a peer")
            }
            guard expected.inputObservation == sampled[i].inputObservation else {
                return differs(i, "input \(expected.inputObservation.map { "\($0.state)" } ?? "none") to "
                    + "\(sampled[i].inputObservation.map { "\($0.state)" } ?? "none")")
            }
            if owner.matches(task.pair.strip) {
                guard inserted != nil || expected.outputObservation == sampled[i].outputObservation else {
                    return differs(i, "output")
                }
            } else if let a = expected.outputObservation, let b = sampled[i].outputObservation,
                      a.state == .noSlot || a.destination.flatMap(OutputAssignment.observed(slotLabel:)) != nil,
                      b.state == .noSlot || b.destination.flatMap(OutputAssignment.observed(slotLabel:)) != nil,
                      a != b { return differs(i, "output") }
            if owner.matches(task.pair.strip), sendTask != nil {
                guard let change = allocationSend, let evidence = expected.sendEvidence
                else { return differs(i, "send change held=\(allocationSend != nil)") }
                expected.sendEvidence = .init(slots: change.footprint, clusters: evidence.clusters)
            }
            return Self.preservedAllocationRow(expected, sampled[i]) || differs(i, "levels, plug-ins or sends")
        }
    }

    func permitsAuxCreation(bus: Int, key: String, offered: [Int]) async -> Bool {
        guard let task = outputTask, task.creationBus == bus, allocationKey == key,
              offered.contains(bus), Set(offered).count == offered.count,
              let population = task.capture.freshPopulation,
              population.checkedOutputs.filter({ $0.source.matches(task.pair.strip) && $0.sendOrdinal == nil })
                  .allSatisfy({ $0.observedBusNumbers == offered }),
              outputAttempted, !outputInverseConsumed,
              await projectIsCurrent(),
              task.pair.track.currentIndex() != nil else { return false }
        return await Self.parentAllowsChoice(journal, key: plan.idempotencyKey)
    }

    static func parentAllowsChoice(_ journal: SagaJournal, key: String) async -> Bool {
        await journal.record(for: key) == .inProgress
    }

    private func performAllocation(_ task: OutputTask, bus: Int, inverse: Bool) async -> CallTool.Result {
        func refused(_ stage: String) -> CallTool.Result {
            Log.info("Approved allocation refused at \(stage)", subsystem: "saga")
            return toolStateCResult(.staleSnapshot, hint: "The approved free Bus or its source could not be proved.",
                extras: ["write_attempted": false])
        }
        let runtime = task.pair.track.runtime
        guard let key = allocationKey else { return refused("allocation_key") }
        let prior = await registry.currentSnapshot
        guard prior.projectEpoch == registryProjectEpoch, inverse || prior == task.capture.targetSnapshot else {
            return refused("registry_snapshot")
        }
        let result: CallTool.Result
        if inverse {
            guard await journal.record(for: "remove_" + key) == nil else { return refused("removal_journal") }
            outputInverseConsumed = true
            let removal: [String: Value] = ["receipt": .string(key), "confirmed": .bool(true)]
            result = await MixerDispatcher.auxRequest("remove_aux_bus_verified", removal, journal,
                projectEpoch: registryProjectEpoch) {
                await OperationTraceWriteBoundaryArm.armed(OperationTraceContext.current?.traceID) {
                    toolTextResult(await AccessibilityChannel.removeAuxBus(params: ["receipt": key],
                        runtime: runtime, compensatingRepair: true))
                }
            }
        } else {
            if let send = sendTask {
                guard let change = allocationSend, let desired = send.desired,
                      await AccessibilityChannel.readChangedSendObservation(change, runtime: runtime).assignment == desired
                else { return refused("send_readback") }
            }
            let intent: [String: Value] = ["via": .string("output"), "bus": .int(bus),
                "target_ref": .string(task.mixerRef.rawValue)]
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(intent),
                  let session = await journal.auxSession(for: registryProjectEpoch),
                  await journal.record(for: key) == nil else { return refused("preview_journal") }
            let preview = AuxBus.Execution(session: session, request: AuxBus.digest(data), journal: journal, key: key)
            let params = ["via": "output", "bus": String(bus)]
            // The verified Send before this step drew the source again; route from that strip.
            let source = (outputPair ?? task.pair).strip
            let reading = await AuxBus.$execution.withValue(preview) {
                await ApprovedSessionRepair.$current.withValue(self) {
                    await AXMixerStripBinding.$current.withValue(source) {
                        await AccessibilityChannel.ensureAuxBus(params: params, runtime: runtime)
                    }
                }
            }
            guard let hash = AuxBus.creationHash(reading, bus: bus, before: task.before) else {
                let fields = decodedJSONObject(reading.message) ?? [:]
                let why = ["error", "reason", "strip_unproved_reason", "hint", "outcome"].compactMap { fields[$0] as? String }
                Log.info("Approved allocation preview refused: \(why)", subsystem: "saga")
                return toolStateCResult(.staleSnapshot,
                    hint: "The live output and Bus availability did not prove the approved allocation. No route was pressed.",
                    extras: ["write_attempted": false, "reason": "allocation_menu_or_source_mismatch", "bus": bus])
            }
            guard await projectIsCurrent(), task.pair.track.currentIndex() != nil else { return refused("project_or_header") }
            let approved = intent.merging(["confirmed": .bool(true), "allow_create_aux": .bool(true),
                "idempotency_key": .string(key), "confirmed_plan_hash": .string(hash)]) { _, new in new }
            outputAttempted = true
            result = await MixerDispatcher.auxRequest("ensure_aux_bus_verified", approved, journal,
                projectEpoch: registryProjectEpoch) {
                await ApprovedSessionRepair.$current.withValue(self) {
                    await AXMixerStripBinding.$current.withValue(source) {
                        await OperationTraceWriteBoundaryArm.armed(OperationTraceContext.current?.traceID) {
                            toolTextResult(await AccessibilityChannel.ensureAuxBus(params: params, runtime: runtime))
                        }
                    }
                }
            }
        }
        allocationRestored = false
        guard let fields = decodedJSONObject(sharedOutputText(result)) else {
            await registry.bumpTopologyGeneration()
            return result
        }
        guard fields["write_attempted"] as? Bool != false else {
            let why = ["error", "reason", "strip_unproved_reason", "hint"].compactMap { fields[$0] as? String }
            Log.info("Approved allocation confirmation refused: \(why)", subsystem: "saga")
            return result
        }
        await registry.bumpTopologyGeneration()
        guard AuxBus.restored(fields), fields["state"] as? String == "A",
              !inverse || fields["repair_compensation"] as? Bool == true,
              fields[inverse ? "aux_removed" : "changed"] as? Bool == true,
              await renewAllocation(task, from: prior) else {
            let seen = ["state", "reason", "error", "outcome", "restoration", "hint"].compactMap { key in fields[key].map { "\(key)=\($0)" } }
            Log.info("Approved allocation not proved: inverse=\(inverse) \(seen)", subsystem: "saga")
            if fields["state"] as? String == "A" {
                return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable,
                    extras: ["write_attempted": true, "safe_to_retry": false, "receipt": key]), isError: true)
            }
            return result
        }
        allocationRestored = true
        return result
    }

    private func allocationReading(_ task: OutputTask, bus: Int) async -> OutputAssignment? {
        guard allocationRestored, await projectIsCurrent(allowPendingCancellation: true),
              let key = allocationKey, case .completed(let stored)? = await journal.record(for: key),
              let receipt = stored.auxReceipt, receipt.id == key,
              receipt.session == (await journal.auxSession(for: registryProjectEpoch)),
              receipt.bus == bus, receipt.outputBefore == task.before, receipt.via == .output,
              receipt.document.utf8.elementsEqual(document.utf8), CFEqual(receipt.window, task.pair.track.window),
              let index = task.pair.track.currentIndex(),
              AccessibilityChannel.selectionIsExclusive(index: index, runtime: task.pair.track.runtime),
              await AccessibilityChannel.verifyAuxOutput(receipt, removed: outputInverseConsumed, repair: self,
                  runtime: task.pair.track.runtime),
              await projectIsCurrent(allowPendingCancellation: true),
              task.pair.track.currentIndex() == index,
              AccessibilityChannel.selectionIsExclusive(index: index, runtime: task.pair.track.runtime) else { return nil }
        return outputInverseConsumed ? task.before : task.desired
    }

    func performOutput(
        _ step: SagaStep,
        router: ChannelRouter,
        refreshAfterWrite: @escaping @Sendable () async -> Void = {}
    ) async -> CallTool.Result {
        guard let task = outputTask, supports(step) else { return toolStateCResult(.unsupportedState, extras: ["write_attempted": false]) }
        let inverse = outputAttempted
        let expected = inverse ? task.desired : task.before
        let desired = inverse ? task.before : task.desired
        guard (!inverse || (outputApplied && !outputInverseConsumed)),
              step.params["destination"] == .string(desired.token) else {
            return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
        }
        if inverse, let bus = task.creationBus {
            guard await projectIsCurrent(allowPendingCancellation: true) else {
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
            return await performAllocation(task, bus: bus, inverse: true)
        }
        if changedNameGoals.isEmpty {
            // The Saga just read the owned before-state. The scalar writer
            // independently checks expected_current and the full protected
            // footprint at its final leaf boundary; do not repeat that scan.
            guard outputProof?.permitsRead() == true else {
                Log.info("Canonical output refused: retained before-read custody expired", subsystem: "saga")
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
        } else {
            guard let before = await outputReading(), before == expected else {
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
        }
        guard await projectIsCurrent(allowPendingCancellation: inverse) else {
            Log.info("Canonical output refused: project or operation custody changed before routing", subsystem: "saga")
            return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
        }
        if let bus = task.creationBus {
            return await performAllocation(task, bus: bus, inverse: false)
        }
        if inverse {
            if sendTask != nil, !(await combinedSendBaselineCurrentBeforeOutputInverse()) {
                Log.info("Canonical output refused: the combined Send baseline changed before inverse routing",
                    subsystem: "saga")
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
            let retainedOwnershipIsCurrent: Bool
            if !task.prerequisiteBuses.isEmpty {
                retainedOwnershipIsCurrent = await recheckOutputBusPrerequisites()
            } else {
                // A downstream channel can fail after the real verified write,
                // before this wrapper retains a CheckedOutputEffect. Reacquire
                // the live checkmark and protected footprint here rather than
                // requiring a receipt that the failure path cannot publish.
                retainedOwnershipIsCurrent = await outputReading() == expected
            }
            guard retainedOwnershipIsCurrent else {
                Log.info("Canonical output refused: checked destination or Bus prerequisites changed before inverse routing",
                    subsystem: "saga")
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
        }
        let pair = outputPair ?? task.pair, runtime = pair.track.runtime
        guard let index = pair.strip.currentIndex(runtime: runtime) else {
            Log.info("Canonical output refused: retained source is no longer uniquely current", subsystem: "saga")
            return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
        }
        if !inverse, requiresCombinedOutputSendHandoff { combinedOutputWriterPair = pair }
        if inverse { outputInverseConsumed = true }
        let upstream = AccessibilityChannel.outputChangeObserver
        let response = await AccessibilityChannel.$outputChangeObserver.withValue({ [self] effect in
            if effect.original.track.matches(pair.track), effect.original.strip.matches(pair.strip),
               effect.before == expected, effect.after == desired {
                if inverse { outputRestoredEffect = effect }
                else { outputEffect = effect }
            }
            upstream?(effect)
        }) {
            await Self.$outputLeafPermission.withValue({ [self] popup in
                outputFootprintHeld(pair: pair, assignment: expected, popup: popup)
            }) {
                await AXMixerStripBinding.$current.withValue(pair.strip) {
                    await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                        await SendRemovalSagaAdapter.$checkedReadPeerHeaders.withValue(outputPeerHeaders(pair)) {
                            await Self.$current.withValue(self) {
                                await OperationTraceWriteBoundaryArm.armed(OperationTraceContext.current?.traceID) {
                                    await routedTextResult(router, operation: "mixer.set_output_verified",
                                        params: ["index": String(index), "destination": desired.token, "expected_current": expected.token])
                                }
                            }
                        }
                    }
                }
            }
        }
        let text = sharedOutputText(response)
        guard let body = decodedJSONObject(text), body["write_attempted"] as? Bool == true else { return response }
        outputAttempted = true
        let changedEffect = inverse ? outputRestoredEffect : outputEffect
        var renewedThisOutput: AccessibilityChannel.OriginalHeaderSourceRenewal?
        let priorCensus = outputRenewal?.observation.strips
            ?? task.capture.channelStrips.compactMap { $0.physicalBinding?.strip }
        let currentCensus = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: pair.strip.mixer, runtime: runtime.ax)?.strips
        let sourceRetired = pair.strip.currentIndex(runtime: runtime) == nil
        // A committed output can redraw an existing peer without retiring the
        // source. Renew only through the original header and its actual inverse;
        // the unchanged protected-value comparison still decides acceptance.
        // A response that is still State B can have crossed the actual write
        // boundary. Renew observation as for a retired source; only the fresh
        // checked assignment and protected footprint can establish its effect.
        let peerRedrawn = !sourceRetired
            && priorCensus.count == task.capture.channelStrips.count
            && currentCensus.map { current in
                current.count == priorCensus.count
                    && !zip(current, priorCensus).allSatisfy { CFEqual($0, $1) }
            } == true
        if let changedEffect {
            outputPair = changedEffect.current
            if let renewal = changedEffect.renewal {
                outputRenewal = renewal
                outputProof = renewal.observation
                renewedThisOutput = renewal
            }
        }
        if renewedThisOutput == nil, sourceRetired || peerRedrawn {
            let renewal = await AccessibilityChannel.renewSourceThroughOriginalHeader(pair, original: pair.strip, runtime: runtime,
                sourceDisposition: sourceRetired ? .retiredOriginal : .survivingOriginal,
                observingPeerHeaders: outputPeerHeaders(pair))
            guard let owned = renewal.source, owned.permits(runtime: runtime) else {
                return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: ["write_attempted": true]), isError: true)
            }
            outputPair = owned.pair
            outputRenewal = owned
            renewedThisOutput = owned
        }
        // Refresh while the child trace is still private, after retaining only
        // the writer-caused source/census renewal. The refresh can expose a
        // separate post-write input or peer change; it must precede the checked
        // Bus receipt and may never be adopted as part of the writer's effect.
        await refreshAfterWrite()
        outputRefreshPerformed = true
        if body["state"] as? String == "A", let changedEffect {
            guard await retainCheckedOutputEffect(changedEffect, assignment: desired, restored: inverse) else {
                return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable,
                    extras: ["operation": "mixer.set_output_verified", "write_attempted": true,
                        "hint": "The output leaf verified, but its independent checked assignment or protected post-write footprint did not remain current."]), isError: true)
            }
            if changedNameGoals.isEmpty { return response }
        }
        // A single-output step is verified by the Saga's mandatory independent
        // read below. Coupled naming retains its separate renewal/read contract.
        if changedNameGoals.isEmpty { return response }
        if let after = await outputReading(), after == desired {
            if let renewal = renewedThisOutput,
               let goal = changedNameGoals.first(where: { $0.reference == task.reference }),
               let nameProof = nameExecutions[goal.reference]?.inverse {
                guard let renewed = await ExactTrackNameAdapter.renewingOwnedCoupledName(nameProof, through: renewal) else {
                    return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: ["write_attempted": true]), isError: true)
                }
                nameExecutions[goal.reference, default: .init()].inverse = renewed
            }
            outputApplied = !inverse
        }
        return response
    }

    private func sharedOutputText(_ response: CallTool.Result) -> String {
        if case .text(let text, _, _) = response.content.first { return text }
        return ""
    }

    // With no other goal to protect, the single step's mandatory live
    // before-state is also the complete availability test for this plan.
    var hasSingleStepAndGoal: Bool {
        guard plan.steps.count == 1 else { return false }
        let tasks = [mixerTask != nil, sortTask != nil, outputTask != nil, inputTask != nil, sendTask != nil]
        return tasks.filter { $0 }.count + nameGoals.count + colorGoals.count + receiverKeeps.count + layoutSteps.count == 1
    }

    var verifiesMatchingNamesOnly: Bool { !nameGoals.isEmpty && mixerTask == nil && inputTask == nil && plan.steps.isEmpty }
    var verifiesReceiverKeepsOnly: Bool { !receiverKeeps.isEmpty && nameGoals.isEmpty && mixerTask == nil && plan.steps.isEmpty }
    var verifiesMatchingSendOnly: Bool { sendTask.map { $0.desired == $0.before } == true && plan.steps.isEmpty }
    var hasMatchingInputGoal: Bool { inputTask.map { $0.desired == $0.before } ?? false }
    var verifiesMatchingInputOnly: Bool { hasMatchingInputGoal && plan.steps.isEmpty }
    var verifiesMatchingSortOnly: Bool {
        sortTask.map { $0.before == $0.policy.expectedOrder } == true && mixerTask == nil && plan.steps.isEmpty
    }
    static func stepBudget(_ step: SagaStep) -> Double {
        2 * (OperationRegistry.specs.first { $0.id == step.operationID }?.deadline.seconds ?? DeadlineClass.saga.seconds)
    }

    static var nameStepBudget: Double {
        2 * (OperationRegistry.spec(tool: ToolID.logicTracks.rawValue, command: "rename")?.deadline.seconds
            ?? DeadlineClass.short.seconds)
    }

    func isLayoutStep(_ step: SagaStep) -> Bool {
        renameCapture != nil && (step.operationID == .tracksStack || step.operationID == .tracksSortVerified)
    }
    private var layoutSteps: [SagaStep] { plan.steps.filter(isLayoutStep) }

    private var colorWriteCount: Int { colorGoals.values.filter { $0.before != $0.after }.count }

    var isNameBatch: Bool {
        // One name takes the same way: the older one refused it on 13.0.1 (selection_not_exclusive).
        !plan.steps.isEmpty && plan.steps.count == changedNameGoals.count + min(1, colorWriteCount) + layoutSteps.count
            && plan.canonicalStepIDs?.count == plan.steps.count
            && plan.steps.allSatisfy { ([.tracksRename, .tracksSetColorVerified].contains($0.operationID) || isLayoutStep($0)) && supports($0) }
    }

    var hasMatchingNameGoals: Bool { !nameGoals.isEmpty }

    /// The same issued-name proof is used before a composed forward action and
    /// for the final whole-goal receipt. It never supplies inverse permission.
    var hasMixerGoal: Bool { mixerTask != nil }

    // The no-navigation ordered capture has one physical pair per track.
    // Read the entire captured population once per boundary, including untouched
    // outputs. Only this adapter's receipts can change a peer's expected bytes.
    private func orderedEvidence(_ capture: SessionPopulationObservation.Capture,
                                 afterExecution: Bool) async -> [[String: Any]]? {
        let start = ContinuousClock.now
        var stripReads = 0, headerReads = 0
        defer {
            let t = start.duration(to: .now).components
            Log.info("name_population final=\(afterExecution) headers=\(headerReads) strips=\(stripReads) ms=\(t.seconds * 1000 + t.attoseconds / 1_000_000_000_000_000)", subsystem: "ax")
        }
        func refused(_ what: String) -> [[String: Any]]? {
            Log.info("Name batch refused: \(what), final=\(afterExecution)", subsystem: "ax")
            return nil
        }
        guard let batch = orderedBatch ?? ExactTrackNameAdapter.OrderedBatch(capture), let first = batch.pairs.first else { return refused("tracks and strips") }
        guard let snapshot = capture.targetSnapshot, await registry.currentSnapshot == snapshot else { return refused("a newer snapshot") }
        guard await Self.originalSelectionSettles(originalSelectionHeld) else { return refused("selection") }
        guard AXTrackBinding.Binding.currentIndices(of: batch.pairs.map(\.track)) == batch.pairs.indices.map({ Optional($0) })
        else { return refused("track order") }
        guard case .found(let mixer) = AXMixerStripBinding.currentMixerLookup(in: first.track.window, runtime: first.track.runtime),
              CFEqual(mixer, first.strip.mixer),
              let census = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: first.track.runtime.ax),
              census.strips.count == capture.channelStrips.count else { return refused("mixer census") }
        var evidence: [[String: Any]] = []
        var samples: [TargetReference: ObservedState] = [:]
        for (i, strip) in batch.strips.enumerated() {
            guard ExactTrackNameAdapter.operationPermitted(), let physical = strip.physicalBinding,
                  CFEqual(physical.strip, census.strips[i]), CFEqual(physical.mixer, mixer),
                  let initialStrip = strip.name else {
                return refused("strip \(i) mixer=\(strip.physicalBinding.map { CFEqual($0.mixer, mixer) } as Any) "
                    + "strip=\(strip.physicalBinding.map { CFEqual($0.strip, census.strips[i]) } as Any)")
            }
            let pair = batch.pairs.indices.contains(i) ? batch.pairs[i] : nil
            let goal = pair.flatMap { held in nameGoals.first { $0.binding.matches(held.track) } }
            let effect = goal.flatMap { nameExecutions[$0.reference]?.inverse }.flatMap(ExactTrackNameAdapter.recordedNameEffect)
            let expectedStrip = effect?.stripName ?? initialStrip
            stripReads += 1
            guard case .success(let observed?) = AXPluginInstanceIdentity.stripNameResult(physical.strip,
                runtime: first.track.runtime.ax, batching: true),
                  ExactTrackNameAdapter.stripMatches(observed, expected: expectedStrip, strip: physical.strip,
                    runtime: first.track.runtime.ax) else { return refused("strip name at index \(i)") }
            guard let pair else { continue }
            let expected = effect?.trackName ?? capture.tracks[i].name
            headerReads += 1
            guard case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: pair.track.header,
                runtime: pair.track.runtime.ax), name.utf8.elementsEqual(expected.utf8) else { return refused("header name at index \(i)") }
            guard let goal else { continue }
            guard !afterExecution || effect != nil || goal.before.utf8.elementsEqual(goal.name.utf8), effect?.matches(pair) != false,
                  name.utf8.elementsEqual((effect == nil ? goal.before : goal.name).utf8),
                  let target = await registry.resolve(goal.reference), target.physicalTrack?.matches(pair.track) == true,
                  target.descriptor.trackName.utf8.elementsEqual(name.utf8),
                  let original = capture.channelStrips[i].physicalBinding, let ref = capture.mixerReference(at: i),
                  await registry.resolve(ref)?.physicalMixerStrip?.matches(original) == true
            else { return refused("reference at index \(i)") }
            func sample(_ value: String) -> Any? {
                let read = SagaReadEvidence(readSource: .axTrackName, provenance: .liveIndependent, trackIndex: i,
                    projectReference: projectRef.rawValue, field: "name", observed: .string(value),
                    sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
                samples[goal.reference] = .init(value: .string(value), evidence: read.summary, read: read)
                return try? JSONSerialization.jsonObject(with: JSONEncoder().encode(read))
            }
            headerReads += 1
            guard let before = sample(name), case .success(let final?) = AXValueExtractors.extractTrackNameResult(
                from: pair.track.header, runtime: pair.track.runtime.ax), final.utf8.elementsEqual(expected.utf8),
                let read = sample(final) else { return refused("second header name at index \(i)") }
            evidence.append(["target_ref": goal.reference.rawValue, "before": before, "read": read])
        }
        guard evidence.count == nameGoals.count, await projectIsCurrent(), await registry.currentSnapshot == snapshot,
              originalSelectionHeld(), case .success(let headers) = AXHelpers.childrenResult(batch.rail, runtime: first.track.runtime.ax),
              headers.elementsEqual(batch.pairs, by: { CFEqual($0, $1.track.header) }),
              let closing = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: first.track.runtime.ax),
              closing.strips.elementsEqual(census.strips, by: { CFEqual($0, $1) }) else { return refused("closing census") }
        var colorSamples: [TargetReference: ObservedState] = [:]
        if !colorGoals.isEmpty || !layoutRowIDs.isEmpty {
            guard let path = capture.project.filePath, let digest = savedDigest else { return refused("saved digest") }
            if nameExecutions.isEmpty {
                guard let saved = try? SavedTrackColor.Reader.live.read(path), saved.sha == digest else { return refused("saved file") }
                for (ref, id) in layoutRowIDs {
                    guard let i = capture.tracks.firstIndex(where: { capture.issued?.byTrackIndex[$0.id]?.rawValue == ref }),
                          saved.visible.indices.contains(i),
                          SessionOrganizePlanner.savedIdentity(saved.rows, at: saved.visible[i]) == id
                    else { return refused("saved twin identity") }
                }
                for (ref, goal) in colorGoals {
                    guard let reading = goal.observed(saved),
                          reading.value == .int(writtenColors.contains(ref) ? goal.after : goal.before) else { return refused("saved color") }
                    colorSamples[ref] = reading
                }
            } else {
                // Names dirty the document. The independently verified colour saves must
                // still be the exact saved generation, never inferred from a dirty rail.
                guard writtenColors.count == colorWriteCount,
                      let file = try? OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path)),
                      let bytes = try? Data(contentsOf: file), OfflineOrganize.sha256(Array(bytes)) == digest
                else { return refused("saved colors \(writtenColors.count)/\(colorWriteCount)") }
                colorSamples = retainedColorSamples
            }
            retainedColorSamples = colorSamples
        }
        if !afterExecution {
            orderedBatch = batch
            let order = capture.tracks.compactMap { capture.issued?.byTrackIndex[$0.id]?.rawValue }
            orderedAvailability = plan.steps.enumerated().map { i, step in
                if isLayoutStep(step) {
                    return SagaBeforeStateAvailability(stepIndex: i, state: layoutObservation(step, order: order, groups: [:]))
                }
                return SagaBeforeStateAvailability(stepIndex: i, state: step.targetRef.flatMap { step.operationID == .tracksSetColorVerified ? colorSample(colorSamples) : samples[$0] })
            }
        }
        return evidence
    }

    // A digest proves the last save, never a color in a dirty document.
    // This final save is part of the confirmed mixed plan, never a read command.
    func finalColorsMatch(router: ChannelRouter) async -> Bool {
        guard let why = await finalColorFault(router: router) else { return true }
        Log.info("Final colours not proved: \(why)", subsystem: "saga")
        return false
    }

    private func finalColorFault(router: ChannelRouter) async -> String? {
        guard !colorGoals.isEmpty || !layoutRowIDs.isEmpty else { return nil }
        guard let path = renameCapture?.project.filePath,
              let doc = SavedTrackColor.Reader.live.document(), doc.path == path,
              await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
              await registry.currentProjectEpoch == registryProjectEpoch else { return "project" }
        if doc.modified {
            guard !nameExecutions.isEmpty || layoutChanged, ExactTrackNameAdapter.operationPermitted(),
                  !Task.isCancelled, await journal.record(for: plan.idempotencyKey) != .cancellationRequested,
                  let file = try? OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path)),
                  let bytes = try? Data(contentsOf: file), OfflineOrganize.sha256(Array(bytes)) == savedDigest,
                  await OfflineProjectEditor.Session.live(router: router).save(path) else { return "save" }
            saves += 1
        }
        let reader = SavedTrackColor.Reader.live
        let current: SavedTrackColor.Snapshot
        do { current = try reader.read(path) } catch { return "saved file: \(error)" }
        guard let capture = renameCapture, let issued = capture.issued else { return "capture" }
        let order = sortedOrder ?? capture.tracks.compactMap { issued.byTrackIndex[$0.id]?.rawValue }
        let originals = Dictionary(uniqueKeysWithValues: capture.tracks.compactMap { row -> (String, String)? in
            guard let ref = issued.byTrackIndex[row.id] else { return nil }
            return (ref.rawValue, nameGoals.first(where: { $0.reference == ref })?.name ?? row.name)
        })
        let headers = Set(layoutSteps.compactMap { step -> Int? in
            guard step.operationID == .tracksStack, step.params["members"] != nil, let ref = step.targetRef else { return nil }
            return order.firstIndex(of: ref.rawValue)
        })
        if let finalStructure {
            guard finalStructure.entries.count == current.rows.count,
                  zip(finalStructure.entries, current.rows).allSatisfy({ entry, row in
                      entry.depth == row.depth && entry.row.name.utf8.elementsEqual(row.name.utf8)
                  }) else { return "saved hierarchy differs" }
        }
        var cursor = 0
        for (i, ref) in order.enumerated() {
            if headers.contains(i) { cursor += 1 }
            guard current.rows.indices.contains(cursor), let name = originals[ref],
                  current.rows[cursor].name.utf8.elementsEqual(name.utf8) else {
                return "row \(cursor) of \(current.rows.count) is not track \(i) of \(order.count)"
            }
            if let id = layoutRowIDs[ref], SessionOrganizePlanner.savedIdentity(current.rows, at: cursor) != id { return "twin identity at \(cursor)" }
            if let id = colorGoals[TargetReference(rawValue: ref)]?.reading.row_uuid,
               Data(current.rows[cursor].rowID).base64EncodedString() != id { return "row identity at \(cursor)" }
            cursor += 1
            if let original = capture.tracks.first(where: { issued.byTrackIndex[$0.id]?.rawValue == ref }),
               original.stackCollapsed == true {
                cursor = LogicProjectData.spanEnd(current.rows.map(\.depth), cursor - 1)
            }
        }
        guard cursor == current.rows.count else { return "rows \(cursor) of \(current.rows.count)" }
        let byRow = Dictionary(grouping: current.rows.indices, by: { Data(current.rows[$0].rowID).base64EncodedString() })
        for goal in colorGoals.values {
            guard let uuid = goal.reading.row_uuid, let matches = byRow[uuid], matches.count == 1,
                  let index = matches.first else { return "row identity of a coloured track" }
            let live = current.savedReading(index)
            guard live.known, live.object_uuid == goal.reading.object_uuid,
                  live.strip == goal.reading.strip, live.palette_index == goal.after else {
                return "colour of row \(index): known=\(live.known) object=\(live.object_uuid == goal.reading.object_uuid) "
                    + "strip=\(live.strip ?? "nil")/\(goal.reading.strip ?? "nil") palette=\(live.palette_index as Any)/\(goal.after)"
            }
        }
        return (try? SavedTrackColor.Reader.live.check(path)) != nil ? nil : "document changed"
    }

    func nameGoalEvidence(requiringMixerGoal: Bool = false, afterExecution: Bool = false) async -> [[String: Any]]? {
        if layoutChanged {
            func unproved(_ why: String) -> [[String: Any]]? {
                Log.info("Final layout not proved: \(why)", subsystem: "saga")
                return nil
            }
            verifiedLayoutSnapshot = nil
            guard let snapshot = layoutSnapshot, await registry.currentSnapshot == snapshot,
                  let live = readLayout(), let capture = renameCapture,
                  await cache.currentProjectIdentity()?.epoch == cacheProjectEpoch,
                  await registry.currentProjectEpoch == registryProjectEpoch else { return unproved("project or list") }
            let order = sortedOrder
                ?? capture.tracks.compactMap { capture.issued?.byTrackIndex[$0.id]?.rawValue }
            if !colorGoals.isEmpty || !layoutRowIDs.isEmpty {
                guard writtenColors.count == colorWriteCount, let path = capture.project.filePath,
                      let file = try? OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path)),
                      let bytes = try? Data(contentsOf: file), OfflineOrganize.sha256(Array(bytes)) == savedDigest
                else { return unproved("saved file") }
            }
            guard Set(live.groups.keys) == createdStacks, live.order == order, !afterExecution || live.groups.count == layoutSteps.filter({ $0.params["members"] != nil }).count
            else { return unproved("order=\(live.order == order) stacks=\(live.groups.count)/\(createdStacks.count)") }
            if let verifiedMixer {
                var restoration = AccessibilityChannel.StackRestoration()
                defer { recordMixerScroll(restoration.scrollEffects) }
                guard let first = capture.tracks.first?.physicalBinding,
                      let fresh = await AccessibilityChannel.stackDrawing(first.runtime, owner: first.window,
                          restoration: &restoration), restoration.restored,
                      AccessibilityChannel.sameStackRoutes(fresh.routes, verifiedMixer.routes),
                      fresh.follows(verifiedMixer) else { return unproved("mixer") }
            }
            guard await registry.currentSnapshot == snapshot else { return unproved("references") }
            finalStructure = live.structure
            verifiedLayoutSnapshot = snapshot
            return nameGoals.map { ["target_ref": $0.reference.rawValue, "name": $0.name] }
        }
        guard hasMatchingNameGoals, FeatureFlags.adr004MutationSaga,
              await projectIsCurrent(), await registry.resolveCurrentProject(allocationProject ?? projectRef) != nil else {
            return nil
        }
        if isNameBatch, !requiringMixerGoal, changedNameGoals.count + min(1, colorWriteCount) + layoutSteps.count == plan.steps.count,
           nameGoals.allSatisfy({ $0.mixerRef == nil }), let capture = renameCapture,
           capture.freshPopulation?.selectionAssociations.first?.source == "held_unique_order_selected_child" {
            return await orderedEvidence(capture, afterExecution: afterExecution)
        }
        func independentRead(_ goal: NameGoal) async -> SagaReadEvidence? {
            let continuing = !afterExecution && nameExecutions[goal.reference]?.inverse != nil
            let expected = afterExecution || continuing ? goal.name : goal.before
            guard await projectIsCurrent(),
                  let target = await registry.resolve(allocationTrack ?? goal.reference), target.kind == .track,
                  target.physicalTrack?.matches(goal.binding) == true,
                  target.descriptor.trackName.utf8.elementsEqual(expected.utf8),
                  let index = goal.binding.currentIndex(),
                  case .success(let name?) = AXValueExtractors.extractTrackNameResult(
                    from: goal.binding.header, runtime: goal.binding.runtime.ax),
                  name.utf8.elementsEqual(expected.utf8),
                  goal.binding.currentIndex() == index,
                  let after = await registry.resolve(allocationTrack ?? goal.reference), after.physicalTrack?.matches(goal.binding) == true,
                  await projectIsCurrent(), originalSelectionHeld() else {
                return nil
            }
            if let capture = renameCapture,
               goal.mixerRef != nil || changedNameGoals.contains(where: { $0.reference == goal.reference }) {
                let observed: String?
                if afterExecution, outputAttempted, let task = outputTask, task.creationBus != nil,
                   let proof = nameExecutions[goal.reference]?.inverse {
                    guard let effect = ExactTrackNameAdapter.recordedNameEffect(proof),
                          effect.trackName.utf8.elementsEqual(expected.utf8),
                          !outputInverseConsumed, allocationRestored else { return nil }
                    // The two header reads bracket the independent allocation reading below.
                    // That census compares the live Mixer name with this exact name effect.
                    observed = name
                } else if afterExecution || continuing, let proof = nameExecutions[goal.reference]?.inverse {
                    // Track-origin aliases may leave the Mixer name unchanged.
                    // An explicitly approved Mixer-origin coupled_after may not.
                    // Frozen receipt data is corroborated by the native read below;
                    // it cannot turn an unsatisfied Mixer goal into completion.
                    if goal.mixerRef != nil {
                        guard let effect = ExactTrackNameAdapter.recordedNameEffect(proof),
                              effect.stripName.utf8.elementsEqual(expected.utf8) else { return nil }
                    }
                    observed = await ExactTrackNameAdapter.readOwnedCoupledName(proof, ownedPeerEffects: ownedNameEffects)
                } else {
                    observed = await ExactTrackNameAdapter.readCapturedCoupledName(nameAction(goal),
                        capture: capture, registry: registry, capturedRead: nameExecutions[goal.reference]?.capturedRead,
                        ownedPeerEffects: ownedNameEffects)
                }
                guard let coupled = observed,
                    coupled.utf8.elementsEqual(expected.utf8),
                    await projectIsCurrent() else { return nil }
            }
            return SagaReadEvidence(readSource: .axTrackName, provenance: .liveIndependent,
                trackIndex: index, projectReference: projectRef.rawValue, field: "name",
                observed: .string(name), sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
        }
        // Bookend the entire approved set, not just each row: a later deciding
        // read must not silently invalidate an earlier row's name or object.
        var before: [SagaReadEvidence] = []
        for goal in nameGoals {
            guard let read = await independentRead(goal) else {
                return nil
            }
            before.append(read)
        }
        if requiringMixerGoal {
            guard let task = mixerTask, let observed = await reading(), observed.0 == task.desired else { return nil }
        }
        if afterExecution, outputAttempted, let task = outputTask, let bus = task.creationBus {
            guard !outputInverseConsumed, await allocationReading(task, bus: bus) == task.desired else { return nil }
        }
        var evidence: [[String: Any]] = []
        for (offset, goal) in nameGoals.enumerated() {
            guard let read = await independentRead(goal),
                  let first = before[offset].observed.stringValue,
                  read.observed.stringValue?.utf8.elementsEqual(first.utf8) == true else {
                return nil
            }
            guard let data = try? JSONEncoder().encode(read),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let beforeData = try? JSONEncoder().encode(before[offset]),
                  let beforeObject = try? JSONSerialization.jsonObject(with: beforeData) else {
                return nil
            }
            evidence.append(["target_ref": goal.reference.rawValue, "before": beforeObject, "read": object])
        }
        if requiringMixerGoal {
            guard let task = mixerTask, let observed = await reading(), observed.0 == task.desired else { return nil }
        }
        guard await projectIsCurrent(), await registry.resolveCurrentProject(allocationProject ?? projectRef) != nil,
              originalSelectionHeld() else {
            return nil
        }
        return evidence
    }

    func performName(_ step: SagaStep, router: ChannelRouter,
        restoredInput: AccessibilityChannel.ChangedInputObservation? = nil) async -> CallTool.Result {
        let start = ContinuousClock.now
        defer { logOrganizeTime(step, phase: "write", start: start) }
        let batch = await batch(for: step)
        if orderedBatch != nil, !plan.steps.contains(step), batch == nil {
            return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
        }
        return await ExactTrackNameAdapter.$orderedBatch.withValue(batch) {
            await performHeldName(step, router: router, restoredInput: restoredInput)
        }
    }

    private var savedDuringUndo = false

    static func restoredColorDigest(path: String, expected: String, reader: SavedTrackColor.Reader,
                                    save: (String) async -> Bool,
                                    colorsMatch: (SavedTrackColor.Snapshot) -> Bool) async -> (Bool, String?) {
        guard reader.document()?.path.utf8.elementsEqual(path.utf8) == true,
              let file = try? OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path)),
              let bytes = try? Data(contentsOf: file), OfflineOrganize.sha256(Array(bytes)) == expected,
              ExactTrackNameAdapter.operationPermitted(), await save(path) else { return (false, nil) }
        guard let saved = try? reader.read(path), colorsMatch(saved) else { return (true, nil) }
        return (true, saved.sha)
    }

    private func saveRestoredNames(router: ChannelRouter) async {
        let expected = savedDigest
        // Never let a failed save or a mismatched peer authorize a later color inverse.
        savedDigest = nil
        guard let expected, let path = renameCapture?.project.filePath,
              await projectIsCurrent(allowPendingCancellation: true) else { return }
        (savedDuringUndo, savedDigest) = await Self.restoredColorDigest(
            path: path, expected: expected, reader: .live, save: OfflineProjectEditor.Session.live(router: router).save
        ) { saved in
            colorGoals.allSatisfy { ref, goal in
                goal.observed(saved)?.value == .int(writtenColors.contains(ref) ? goal.after : goal.before)
            }
        }
    }

    private func performHeldName(_ step: SagaStep, router: ChannelRouter,
        restoredInput: AccessibilityChannel.ChangedInputObservation?) async -> CallTool.Result {
        guard supports(step), let goal = changedNameGoals.first(where: { $0.reference == step.targetRef }),
              let capture = renameCapture else {
            return toolStateCResult(.unsupportedState, extras: ["write_attempted": false])
        }
        let execution = nameExecutions[goal.reference]
        let restoring = execution?.ran == true && execution?.inverse != nil && step.params["name"] == .string(goal.before)
        guard await projectIsCurrent(allowPendingCancellation: restoring) else {
            Log.info("Held name refused: project", subsystem: "ax")
            return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
        }
        let runtime = goal.binding.runtime
        let preserving: (@Sendable (Bool, AXUIElement?) -> Bool)?
        let afterVerifiedWrite: ExactTrackNameAdapter.PostVerifiedWrite?
        if let task = nameFootprintTask {
            guard await outputReading() == task.before else {
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
            let beforeName = restoring ? goal.name : goal.before
            let afterName = restoring ? goal.before : goal.name
            let baseline = outputProof
            let previousEffect = execution?.inverse.flatMap(ExactTrackNameAdapter.recordedNameEffect)
            preserving = { [self] preview, editor in
                let pair = outputPair ?? task.pair
                if restoring, previousEffect?.matches(pair) != true { return false }
                let names = preview ? [beforeName, afterName] : [beforeName]
                let stripNames = previousEffect.map { effect in
                    effect.stripName.utf8.elementsEqual(beforeName.utf8) ? names : [effect.stripName]
                }
                return outputFootprintHeld(pair: pair, assignment: task.before,
                    ownedNamePreview: names, ownedNameEditor: editor, ownedStripNamePreview: stripNames)
            }
            afterVerifiedWrite = { [self] transport, effect in
                let pair = outputPair ?? task.pair
                // The writer has already verified its own name effect. A pending
                // journal cancellation must not abandon this owned UI cleanup or
                // its inverse receipt; all native custody/gate/deadline checks stay.
                guard let effect, effect.matches(pair), effect.trackName.utf8.elementsEqual(afterName.utf8),
                      let baseline, await projectIsCurrent(allowPendingCancellation: true),
                      let renewed = heldOutputProof(pair, restorationBaseline: baseline) else { return false }
                if let source = outputRenewal {
                    // The verified own menu commit may move focus to the held
                    // rail. Continue the same native source/census with the new
                    // owner, never consult and then revive its prior focus proof.
                    guard source.pair.strip.matches(pair.strip), source.pair.track.matches(pair.track),
                          source.observation.strips.count == renewed.strips.count,
                          zip(source.observation.strips, renewed.strips).allSatisfy({ CFEqual($0, $1) }) else { return false }
                    outputRenewal = .init(pair: source.pair, index: source.index, original: source.original,
                        originalTrack: source.originalTrack, observation: renewed)
                }
                // This new owner validates the same original population and
                // old UI baseline. The old owner is never consulted/revived.
                outputProof = renewed
                guard outputFootprintHeld(pair: pair, assignment: task.before, verifiedNameEffect: effect),
                      await renewed.restoreCommittedFocus(source: pair.strip, expectedName: effect.stripName,
                        transport: transport, preservingFootprint: { [self] in
                            outputFootprintHeld(pair: pair, assignment: task.before, verifiedNameEffect: effect)
                        }, referenceIsCurrent: { [self] in
                          await projectIsCurrent(allowPendingCancellation: true)
                              && pair.track.currentIndex() != nil && pair.strip.currentIndex(runtime: runtime) != nil
                      }, stoppingWhen: { !ExactTrackNameAdapter.operationPermitted() }) else { return false }
                return true
            }
        } else { preserving = nil; afterVerifiedWrite = nil }
        let receipt: ExactTrackNameAdapter.Receipt
        if restoring, let proof = execution?.inverse {
            nameExecutions[goal.reference, default: .init()].inverse = nil
            nameExecutions[goal.reference, default: .init()].restoredInputControl = nil
            receipt = await ExactTrackNameAdapter.inverse(proof, router: router,
                liveTrackName: { AXLogicProElements.trackName(at: $0, runtime: runtime) },
                liveTrackNames: { AXLogicProElements.trackNames(runtime: runtime) }, preservingFootprint: preserving,
                afterVerifiedWrite: afterVerifiedWrite)
            Log.info("Restored-name inverse receipt: status=\(receipt.status),proof_present=\(receipt.inverse != nil)", subsystem: "saga")
            nameExecutions[goal.reference, default: .init()].restored = receipt.inverse
            if receipt.status == .applied, let task = inputTask, let owned = restoredInput,
               goal.reference == task.reference {
                func unavailable(_ stage: String) -> CallTool.Result {
                    Log.info("Restored-name presentation refused at \(stage)", subsystem: "saga")
                    // A later scalar name read must not turn failed native
                    // presentation/protection verification into full compensation.
                    nameExecutions[goal.reference, default: .init()].restored = nil
                    nameExecutions[goal.reference, default: .init()].restoredInputControl = nil
                    return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable,
                        extras: ["write_attempted": true,
                            "hint": "The restored name's original input presentation could not be independently refreshed."]), isError: true)
                }
                let pair = owned.current
                guard let proof = receipt.inverse,
                      let effect = ExactTrackNameAdapter.recordedNameEffect(proof), effect.matches(pair),
                      pair.track.matches(goal.binding), owned.after == task.before, owned.permits(),
                      await projectIsCurrent(allowPendingCancellation: true) else { return unavailable("receipt_scope") }
                func aliases() -> [String] {
                    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { attribute in
                        AXHelpers.getAttribute(pair.strip.strip, attribute as String, runtime: runtime.ax) as String?
                    }
                }
                // Logic can retain the forward name on the physical group/focus
                // after the inverse editor commit. Refresh only this observed
                // stale alias; redundant popup cycles can retire unrelated peers.
                if !effect.stripName.utf8.elementsEqual(goal.name.utf8),
                   aliases().contains(where: { $0.utf8.elementsEqual(goal.name.utf8) }) {
                    // The inverse input was already independently checked. Try
                    // the existing original-header presentation excursion first:
                    // another input popup can retire that verified native control.
                    let initial = await AccessibilityChannel.renewSourceThroughOriginalHeader(pair,
                        original: pair.strip, runtime: runtime, sourceDisposition: .survivingOriginal,
                        observingPeerHeaders: outputPeerHeaders(pair))
                    guard let current = initial.source, current.pair.strip.matches(pair.strip),
                          current.originalTrack.matches(pair.track), current.permits(runtime: runtime),
                          let currentProof = await ExactTrackNameAdapter.renewingOwnedCoupledName(proof, through: current)
                    else { return unavailable("initial_header_observation") }
                    nameExecutions[goal.reference, default: .init()].restored = currentProof
                    outputPair = current.pair; outputRenewal = current; outputProof = current.observation
                    guard outputFootprintHeld(pair: current.pair, assignment: task.sink),
                          case .success(let trackName?) = AXValueExtractors.extractTrackNameResult(
                            from: pair.track.header, runtime: runtime.ax),
                          trackName.utf8.elementsEqual(goal.before.utf8),
                          case .success(let stripName?) = AXPluginInstanceIdentity.stripNameResult(pair.strip.strip, runtime: runtime.ax),
                          stripName.utf8.elementsEqual(effect.stripName.utf8)
                    else { return unavailable("initial_header_footprint") }
                    let currentAliases = aliases()
                    let retainedInput = AXLogicProElements.inputSlotRead(in: pair.strip.strip, runtime: runtime.ax)
                    guard case .source(let retainedLabel) = retainedInput.reading, let retainedControl = retainedInput.control,
                          owned.control.matches(.init(owner: pair.strip, control: retainedControl, source: retainedLabel)),
                          await projectIsCurrent(allowPendingCancellation: true), current.permits(runtime: runtime)
                    else { return unavailable("initial_header_input_control") }
                    if currentAliases.contains(where: { $0.utf8.elementsEqual(effect.stripName.utf8) }),
                       !currentAliases.contains(where: { $0.utf8.elementsEqual(goal.name.utf8) }) {
                        nameExecutions[goal.reference, default: .init()].restoredInputControl = owned.control
                        return receipt.result
                    }
                    guard currentAliases.contains(where: { $0.utf8.elementsEqual(goal.name.utf8) })
                    else { return unavailable("initial_header_alias") }
                    let read = await AXMixerStripBinding.$current.withValue(pair.strip) {
                        await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                            await AccessibilityChannel.getInputBusObservation(runtime: runtime,
                                requiringOriginalInputControl: owned.control, readingOriginalScope: current.observation)
                        }
                    }
                    let message = decodedJSONObject(read.result.message)
                    Log.info("Restored-name input popup receipt: success=\(read.result.isSuccess),assignment_matches=\(read.assignment == .bus(task.before)),control_matches=\(read.inputSlot.map(owned.control.matches) == true),popup=\(message?["popup_menu_state"] as? String ?? "unknown"),focus=\(message?["focus_restoration"] as? String ?? "unknown"),error=\(message?["error"] as? String ?? "none")", subsystem: "saga")
                    Log.info("Restored-name input popup detail: pressed=\(message?["popup_press_succeeded"] as? Bool ?? false),cancelled=\(message?["popup_cancel_succeeded"] as? Bool ?? false),hint=\(message?["hint"] as? String ?? "none")", subsystem: "saga")
                    guard read.result.isSuccess, read.assignment == .bus(task.before),
                          read.inputSlot.map(owned.control.matches) == true,
                          let message,
                          message["popup_menu_state"] as? String == "closed",
                          message["focus_restoration"] as? String == "restored",
                          pair.strip.currentIndex(runtime: runtime) != nil,
                          await projectIsCurrent(allowPendingCancellation: true) else { return unavailable("input_popup") }
                    // The exact source/control survived, but this owned popup can
                    // retire a peer in the name receipt's census. Continue through
                    // the existing original-header observer, never revive that
                    // old census or adopt a replacement source by its name.
                    let observed = await AccessibilityChannel.renewSourceThroughOriginalHeader(pair,
                        original: pair.strip, runtime: runtime, sourceDisposition: .survivingOriginal,
                        observingPeerHeaders: outputPeerHeaders(pair))
                    guard let source = observed.source, source.pair.strip.matches(pair.strip),
                          source.originalTrack.matches(pair.track), source.permits(runtime: runtime),
                          let renewed = await ExactTrackNameAdapter.renewingOwnedCoupledName(currentProof, through: source)
                    else { return unavailable("original_header_observation") }
                    nameExecutions[goal.reference, default: .init()].restored = renewed
                    outputPair = source.pair; outputRenewal = source; outputProof = source.observation
                    guard outputFootprintHeld(pair: source.pair, assignment: task.sink),
                          case .success(let trackName?) = AXValueExtractors.extractTrackNameResult(
                            from: pair.track.header, runtime: runtime.ax),
                          trackName.utf8.elementsEqual(goal.before.utf8),
                          case .success(let stripName?) = AXPluginInstanceIdentity.stripNameResult(pair.strip.strip, runtime: runtime.ax),
                          stripName.utf8.elementsEqual(effect.stripName.utf8),
                          aliases().contains(where: { $0.utf8.elementsEqual(effect.stripName.utf8) }),
                          !aliases().contains(where: { $0.utf8.elementsEqual(goal.name.utf8) }),
                          await projectIsCurrent(allowPendingCancellation: true), source.permits(runtime: runtime)
                    else { return unavailable("restored_footprint") }
                    let currentInput = AXLogicProElements.inputSlotRead(in: pair.strip.strip, runtime: runtime.ax)
                    guard case .source(let label) = currentInput.reading, let control = currentInput.control,
                          owned.control.matches(.init(owner: pair.strip, control: control, source: label)),
                          await projectIsCurrent(allowPendingCancellation: true), source.permits(runtime: runtime)
                    else { return unavailable("retained_input_control") }
                    nameExecutions[goal.reference, default: .init()].restoredInputControl = owned.control
                }
            }
            if receipt.status == .applied, !writtenColors.isEmpty, ownedNameEffects.isEmpty {
                await saveRestoredNames(router: router)
            }
        } else {
            guard execution?.ran != true, step.params["name"] == .string(goal.name) else {
                Log.info("Held name refused: step or previous execution", subsystem: "ax")
                return toolStateCResult(.staleTargetReference, extras: ["write_attempted": false])
            }
            nameExecutions[goal.reference, default: .init()].ran = true
            receipt = await ExactTrackNameAdapter.applyCoupled(nameAction(goal), capture: capture,
                router: router, cache: cache, registry: registry,
                liveTrackName: { AXLogicProElements.trackName(at: $0, runtime: runtime) },
                liveTrackNames: { AXLogicProElements.trackNames(runtime: runtime) },
                capturedRead: execution?.capturedRead,
                ownedPeerEffects: ownedNameEffects, selectionOrigin: selectionOrigin, preservingFootprint: preserving,
                afterVerifiedWrite: afterVerifiedWrite, restoringMixerFocus: sendNameUsesInputFootprint)
            nameExecutions[goal.reference, default: .init()].inverse = receipt.inverse
        }
        if let effects = decodedJSONObject(sharedOutputText(receipt.result))?["track_selection_effects"] as? [String: Any],
           (effects["changed"] as? [String])?.contains("track_selection") == true {
            selectionMoved = true
        }
        return receipt.result
    }

    /// A matching canonical sort is a fresh goal observation, not an unobservable
    /// sort command. Keep the original complete native footprint and registry custody.
    func verifyMatchingSort() async -> SagaJournal.StoredOutcome {
        func refused() -> SagaJournal.StoredOutcome {
            SagaWire.storedOutcome(from: SagaWire.scopedStateC(.staleTargetReference,
                hint: "The approved track order or its retained native footprint could not be independently verified.",
                extras: ["idempotency_key": plan.idempotencyKey,
                    "goal_verification_failure": "approved_matching_sort_unverified",
                    "write_attempted": false, "writes_performed": 0]),
                finalDisposition: .refusedBeforeWrite)
        }
        guard verifiesMatchingSortOnly, let sort = sortTask, await projectIsCurrent(),
              let reading = sortReading(), reading.order == sort.policy.expectedOrder,
              await projectIsCurrent(), let value = Self.sortOrderValue(reading.order) else { return refused() }
        let evidence = SagaReadEvidence(readSource: .axTrackOrder, provenance: .liveIndependent,
            trackIndex: nil, projectReference: projectRef.rawValue, field: "track_order_json",
            observed: value, sampledAt: ISO8601DateFormatter.cacheFormatter.string(from: Date()))
        guard let data = try? JSONEncoder().encode(evidence),
              let read = try? JSONSerialization.jsonObject(with: data) else { return refused() }
        let outcome = SagaOutcome(idempotencyKey: plan.idempotencyKey, state: .completed, complete: true,
            journal: [], stateHistory: [.validated, .running, .completed], preflightIssues: [])
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome)
        guard var body = decodedJSONObject(stored.body) else { return refused() }
        body["write_attempted"] = false; body["writes_performed"] = 0
        body["goal_evidence"] = [["target_ref": projectRef.rawValue, "read": read]]
        return .init(body: HonestContract.jsonString(body), isError: stored.isError)
    }

    /// No scalar operation is dispatched for the names-only case.
    func verifyMatchingNames() async -> SagaJournal.StoredOutcome {
        guard verifiesMatchingNamesOnly, let evidence = await nameGoalEvidence() else {
            return nameGoalRefusal()
        }
        let outcome = SagaOutcome(idempotencyKey: plan.idempotencyKey, state: .completed, complete: true,
            journal: [], stateHistory: [.validated, .running, .completed], preflightIssues: [])
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome)
        guard var body = decodedJSONObject(stored.body) else { return nameGoalRefusal() }
        body["write_attempted"] = false
        body["writes_performed"] = 0
        body["goal_evidence"] = evidence
        return .init(body: HonestContract.jsonString(body), isError: stored.isError)
    }

    func nameGoalRefusal(prefix: SagaOutcome? = nil) -> SagaJournal.StoredOutcome {
        if let prefix, !prefix.journal.isEmpty {
            return SagaWire.interruptedPrefix(plan: plan, prefix: prefix)
        }
        return SagaWire.storedOutcome(from: SagaWire.scopedStateC(.staleTargetReference,
            hint: "The whole approved name set or its originally issued track custody could not be independently verified.",
            extras: ["idempotency_key": plan.idempotencyKey,
                "plan_id": plan.canonicalPlanID as Any, "digest": plan.canonicalDigest as Any,
                "goal_verification_failure": "approved_name_set_unverified",
                "write_attempted": false, "writes_performed": 0]),
            finalDisposition: .refusedBeforeWrite)
    }

    /// A read-only goal failure before the execution journal has applied any step.
    func matchingInputGoalRefusal(reader: InputBusSagaAdapter?) -> SagaJournal.StoredOutcome {
        var extras: [String: Any] = ["goal_verification_failure": "approved_matching_input_unverified",
            "idempotency_key": plan.idempotencyKey, "write_attempted": false, "writes_performed": 0]
        if let receipt = reader?.matchingReadReceipt.flatMap(decodedJSONObject) { extras["input_read_receipt"] = receipt }
        return SagaWire.storedOutcome(from: SagaWire.scopedStateC(.staleTargetReference,
            hint: "The approved input's original native control, protected footprint or checked Bus no longer agrees.",
            extras: extras), finalDisposition: .refusedBeforeWrite)
    }

    /// Reuse the same actual reader across an owned name or verified output step. This returns
    /// observations, never a completed execution or a setter capability.
    func matchingInputGoalEvidence(using reader: InputBusSagaAdapter, afterExecution: Bool = false) async -> [[String: Any]]? {
        guard hasMatchingInputGoal, let task = inputTask else { return nil }
        func current() async -> Bool {
            guard await projectIsCurrent(),
                  let track = await registry.resolve(task.reference), track.kind == .track,
                  track.physicalTrack?.matches(task.pair.track) == true,
                  let mixer = await registry.resolve(task.mixerRef), mixer.kind == .mixerStrip,
                  mixer.physicalMixerStrip?.matches(task.pair.strip) == true,
                  await projectIsCurrent() else { return false }
            return true
        }
        if hasMatchingNameGoals {
            guard await nameGoalEvidence(afterExecution: afterExecution) != nil else { return nil }
        }
        var outputRead: SagaReadEvidence?
        if afterExecution, let output = outputTask {
            guard outputApplied, let step = plan.steps.first, plan.steps.count == 1,
                  let checked = await readOutputState(step, allowingRetainedEffect: false),
                  checked.value == .string(output.desired.token),
                  let read = checked.read else { return nil }
            outputRead = read
        }
        guard await current(), var observed = await reader.readMatchingGoal(cache: cache, registry: registry),
              observed.value == .string("bus:\(task.before)") else { return nil }
        var names: [[String: Any]] = []
        if hasMatchingNameGoals {
            guard let evidence = await nameGoalEvidence(afterExecution: afterExecution),
                  let afterNames = await reader.readMatchingGoal(cache: cache, registry: registry),
                  afterNames.value == observed.value else { return nil }
            // The final input read also corroborates the complete original name
            // footprint after the independent name samples. Neither reader can
            // turn an unchanged goal into a writer or an inverse capsule.
            names = evidence; observed = afterNames
        }
        if outputRead != nil, let output = outputTask {
            // The output's actual checked menu bookends the independent input read.
            // Never turn an old display label or attempted leaf into final goal evidence.
            guard let step = plan.steps.first,
                  let checked = await readOutputState(step, allowingRetainedEffect: false),
                  checked.value == .string(output.desired.token),
                  let read = checked.read else { return nil }
            outputRead = read
        }
        guard observed.value == .string("bus:\(task.before)"),
              let evidence = observed.read, evidence.readSource == .axInputMenuCheckmark,
              evidence.provenance == .liveIndependent,
              let data = try? JSONEncoder().encode(evidence),
              let read = try? JSONSerialization.jsonObject(with: data),
              await current() else { return nil }
        var goalEvidence: [[String: Any]] = [["target_ref": task.reference.rawValue, "mixer_ref": task.mixerRef.rawValue, "read": read]] + names
        if let outputRead, let output = outputTask {
            guard let encoded = try? JSONEncoder().encode(outputRead),
                  let outputEvidence = try? JSONSerialization.jsonObject(with: encoded) else { return nil }
            goalEvidence.append(["target_ref": output.reference.rawValue, "mixer_ref": output.mixerRef.rawValue,
                                 "read": outputEvidence])
        }
        return goalEvidence
    }

    /// Only an empty plan can turn these read-only observations into completion.
    func verifyMatchingInput() async -> SagaJournal.StoredOutcome {
        let reader = InputBusSagaAdapter(matchingInput: self)
        guard verifiesMatchingInputOnly, let reader,
              let evidence = await matchingInputGoalEvidence(using: reader) else {
            return matchingInputGoalRefusal(reader: reader)
        }
        let outcome = SagaOutcome(idempotencyKey: plan.idempotencyKey, state: .completed, complete: true,
            journal: [], stateHistory: [.validated, .running, .completed], preflightIssues: [])
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome)
        guard var body = decodedJSONObject(stored.body) else { return matchingInputGoalRefusal(reader: reader) }
        body["write_attempted"] = false; body["writes_performed"] = 0
        body["goal_evidence"] = evidence
        return .init(body: HonestContract.jsonString(body), isError: stored.isError)
    }

    /// A matching destination is a goal observation, never a scalar no-op or inverse capsule.
    func verifyMatchingSend() async -> SagaJournal.StoredOutcome {
        func refused(_ read: AccessibilityChannel.CheckedOutputReading? = nil) -> SagaJournal.StoredOutcome {
            var extras: [String: Any] = ["goal_verification_failure": "approved_matching_send_unverified",
                "idempotency_key": plan.idempotencyKey, "write_attempted": false, "writes_performed": 0]
            if let read, let receipt = decodedJSONObject(read.result.message) { extras["send_read_receipt"] = receipt }
            return SagaWire.storedOutcome(from: SagaWire.scopedStateC(.staleTargetReference,
                hint: "The approved Send's original native control or independently checked destination no longer agrees.",
                extras: extras), finalDisposition: .refusedBeforeWrite)
        }
        guard verifiesMatchingSendOnly, let task = sendTask else { return refused() }
        func current() async -> Bool {
            let runtime = task.pair.track.runtime
            guard await projectIsCurrent(),
                  let track = await registry.resolve(task.reference), track.kind == .track,
                  track.physicalTrack?.matches(task.pair.track) == true,
                  let mixer = await registry.resolve(task.mixerRef), mixer.kind == .mixerStrip,
                  mixer.physicalMixerStrip?.matches(task.pair.strip) == true,
                  task.pair.track.currentIndex() != nil, task.pair.strip.currentIndex(runtime: runtime) != nil,
                  let control = AXLogicProElements.assignedSendMenuControl(in: task.pair.strip.strip,
                    ordinal: task.ordinal, runtime: runtime.ax), task.control.matches(control),
                  AXLogicProElements.sendSlotObservations(in: task.pair.strip.strip, runtime: runtime.ax) == task.footprint,
                  await projectIsCurrent() else { return false }
            return true
        }
        guard await current() else { return refused() }
        let read = await AXMixerStripBinding.$current.withValue(task.pair.strip) {
            await AXMixerStripBinding.$outputAssociation.withValue(task.pair) {
                await AccessibilityChannel.getOutputObservation(runtime: task.pair.track.runtime, sendOrdinal: task.ordinal,
                    requiringOriginalSendControl: task.control)
            }
        }
        guard read.result.isSuccess, let receipt = decodedJSONObject(read.result.message),
              receipt["popup_menu_state"] as? String == "closed",
              receipt["focus_restoration"] as? String == "restored",
              read.assignment == task.before, read.sendControl?.matches(task.control) == true,
              AXLocalePolicy.isOnlyPostFader(read.sendNonRoutingChecks),
              await current() else { return refused(read) }
        let outcome = SagaOutcome(idempotencyKey: plan.idempotencyKey, state: .completed, complete: true,
            journal: [], stateHistory: [.validated, .running, .completed], preflightIssues: [])
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome)
        guard var body = decodedJSONObject(stored.body) else { return refused() }
        body["write_attempted"] = false; body["writes_performed"] = 0
        body["goal_evidence"] = [["target_ref": task.reference.rawValue, "mixer_ref": task.mixerRef.rawValue,
            "observed_ordinal": task.ordinal, "read": ["read_source": "ax_send_menu_checkmark",
                "provenance": "live_independent", "observed": task.before.token]]]
        return .init(body: HonestContract.jsonString(body), isError: stored.isError)
    }

    private func receiverCurrent(_ goal: ReceiverKeep, renewal: ReceiverRenewal? = nil) async -> Bool {
        let original = goal.input.owner, runtime = goal.presentation.runtime
        let inputBinding = renewal?.input ?? goal.input
        let labelBinding = renewal?.label ?? goal.label
        let owner = inputBinding.owner
        func renewalHeld() -> Bool {
            guard let renewal else { return true }
            guard let pair = goal.pair, pair.strip.matches(original),
                  renewal.source.original.matches(original), renewal.source.originalTrack.matches(pair.track),
                  renewal.source.pair.track.matches(pair.track), renewal.source.pair.strip.matches(owner),
                  renewal.label.owner.matches(owner),
                  renewal.input.source.utf8.elementsEqual(goal.input.source.utf8),
                  renewal.label.label.utf8.elementsEqual(goal.label.label.utf8) else { return false }
            return renewal.source.permits(runtime: runtime)
        }
        // The registry still names the originally approved object. A request-held
        // original-header renewal can verify continuity, never rebind that reference.
        guard await projectIsCurrent(), let reference = await registry.resolve(goal.reference),
              reference.kind == .mixerStrip, reference.physicalMixerStrip?.matches(original) == true,
              renewalHeld(), owner.currentIndex(runtime: runtime) != nil,
              let label = AXLogicProElements.typeNumberLabel(in: owner.strip, runtime: runtime.ax),
              CFEqual(label.control, labelBinding.control), label.label.utf8.elementsEqual(labelBinding.label.utf8) else { return false }
        let input = AXLogicProElements.inputSlotRead(in: owner.strip, runtime: runtime.ax)
        guard let control = input.control, CFEqual(control, inputBinding.control),
              case .source(let source) = input.reading, source.utf8.elementsEqual(inputBinding.source.utf8),
              owner.currentIndex(runtime: runtime) != nil, await projectIsCurrent(), renewalHeld() else { return false }
        return (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
    }

    /// Re-observe these approved native receivers without assigning an input or creating anything.
    func verifyReceiverKeeps() async -> SagaJournal.StoredOutcome {
        func refused(_ read: AccessibilityChannel.CheckedOutputReading? = nil) -> SagaJournal.StoredOutcome {
            var extras: [String: Any] = ["goal_verification_failure": "approved_receiver_keep_unverified",
                "idempotency_key": plan.idempotencyKey, "write_attempted": false, "writes_performed": 0]
            if let read, let receipt = decodedJSONObject(read.result.message) {
                // Read-only popup/focus cleanup uncertainty must survive this wrapper.
                // The receipt is diagnostic data, never a substitute for typed native custody.
                extras["receiver_read_receipt"] = receipt
            }
            return SagaWire.storedOutcome(from: SagaWire.scopedStateC(.staleTargetReference,
                hint: "The approved observed receiver's original type/input custody or checked Bus no longer agrees.",
                extras: extras), finalDisposition: .refusedBeforeWrite)
        }
        guard verifiesReceiverKeepsOnly else { return refused() }
        var evidence: [[String: Any]] = []
        var renewals: [TargetReference: ReceiverRenewal] = [:]
        for goal in receiverKeeps {
            guard await receiverCurrent(goal) else { return refused() }
            let read = await AXMixerStripBinding.$current.withValue(goal.input.owner) {
                await AXMixerStripBinding.$outputAssociation.withValue(goal.pair) {
                    await AccessibilityChannel.getInputBusObservation(runtime: goal.presentation.runtime)
                }
            }
            guard read.assignment == .bus(goal.bus) else { return refused(read) }
            if let source = read.inputRenewal {
                guard let input = read.inputSlot, input.owner.matches(source.pair.strip),
                      source.permits(runtime: goal.presentation.runtime),
                      let label = AXLogicProElements.typeNumberLabel(in: input.owner.strip,
                        runtime: goal.presentation.runtime.ax) else { return refused(read) }
                let renewal = ReceiverRenewal(source: source, input: input,
                    label: .init(owner: input.owner, control: label.control, label: label.label))
                guard await receiverCurrent(goal, renewal: renewal) else { return refused(read) }
                renewals[goal.reference] = renewal
            } else {
                guard read.inputSlot?.matches(goal.input) == true, await receiverCurrent(goal) else { return refused(read) }
            }
            evidence.append(["target_ref": goal.reference.rawValue, "bus": goal.bus,
                "scope": "approved_observed_receiver", "namespace_availability": "not_observed",
                "read": ["read_source": "ax_input_menu_checkmark", "provenance": "live_independent",
                    "observed_bus": goal.bus, "observed_type_label": goal.label.label]])
        }
        // A later receiver's popup can invalidate an earlier observation's native custody.
        for goal in receiverKeeps {
            guard await receiverCurrent(goal, renewal: renewals[goal.reference]) else { return refused() }
        }
        let outcome = SagaOutcome(idempotencyKey: plan.idempotencyKey, state: .completed, complete: true,
            journal: [], stateHistory: [.validated, .running, .completed], preflightIssues: [])
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome)
        guard var body = decodedJSONObject(stored.body) else { return refused() }
        body["write_attempted"] = false; body["writes_performed"] = 0
        body["goal_evidence"] = evidence
        return .init(body: HonestContract.jsonString(body), isError: stored.isError)
    }

    func perform(_ desired: Bool, runtime: AXLogicProElements.Runtime) async -> ChannelResult {
        guard let task = mixerTask else {
            return .error(HonestContract.encodeStateC(error: .unsupportedState, extras: ["write_attempted": false]))
        }
        let before = task.before, binding = task.binding
        let ownedInverse = ran && ownedVisibility != nil && desired == before
        let expected: Bool?
        let expectedMixer: AXUIElement?
        if !ran { expected = before; expectedMixer = binding.mixer }
        else { expected = ownedVisibility ?? (before == task.desired ? before : nil); expectedMixer = ownedMixer ?? binding.mixer }
        guard let expected, desired == task.desired || desired == before,
              // Journal cancellation still denies each new forward boundary below.
              // It must not revoke owned cleanup or the independent post-write
              // proof needed to retain custody for the existing conditional inverse.
              let initial = await navigation(runtime: runtime, allowPendingCancellation: true) else {
            return .error(HonestContract.encodeStateC(error: .staleTargetReference,
                hint: "The retained view custody or conditional inverse is unavailable.", extras: ["write_attempted": false]))
        }
        func focusFailure(attempted: Bool = true, restored: Bool = false) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "The approved Mixer focus transfer or its restoration could not be verified.",
                extras: ["focus_restoration": restored ? "restored" : "unverified", "write_attempted": attempted]))
        }
        let navigation: AccessibilityChannel.OwnedMixerObservationNavigation
        if !desired, !ownedInverse, let destination = binding.survivingFocus, let mixer = binding.mixer {
            guard let current = await initial.approvedVisibility(expectedTransport: binding.transport,
                      stoppingWhen: { [self] in stop(runtime: runtime) }),
                  let visible = current.1, CFEqual(visible, mixer),
                  let candidate = initial.survivingFocus(excluding: binding.mixerOwners + [mixer]),
                  CFEqual(candidate, destination), await projectIsCurrent(), let original = binding.focus
            else { return focusFailure(attempted: false) }
            let moved = await initial.moveApprovedFocus(to: destination, stoppingWhen: { [self] in stop(runtime: runtime) })
            transferredFocus = destination
            guard moved, let held = await self.navigation(runtime: runtime, allowPendingCancellation: true) else {
                let restored = await initial.moveApprovedFocus(to: original, from: destination,
                    stoppingWhen: { [self] in stop(runtime: runtime) })
                transferredFocus = nil
                return focusFailure(restored: restored)
            }
            navigation = held
        } else { navigation = initial }
        let result = await navigation.setFinalVisibility(desired, expectedBefore: expected,
            expectedMixer: expectedMixer, permittingVisibilityChange: { [self] in
                if !ownedInverse, hasMatchingNameGoals, await nameGoalEvidence() == nil { return false }
                guard await projectIsCurrent(allowPendingCancellation: ownedInverse) else { return false }
                if sortTask != nil, !sortFootprintHeld() { return false }
                guard let observed = await navigation.approvedVisibility(expectedTransport: binding.transport,
                    stoppingWhen: { [self] in stop(runtime: runtime) }), observed.0 == expected else { return false }
                if expected {
                    guard let mixer = observed.1, let expectedMixer,
                          CFEqual(mixer, expectedMixer) else { return false }
                }
                if sortTask != nil {
                    guard sortFootprintHeld(),
                          await projectIsCurrent(allowPendingCancellation: ownedInverse) else { return false }
                }
                return true
            }, stoppingWhen: { [self] in stop(runtime: runtime) })
        ran = true
        if case .success(let text) = result, let body = decodedJSONObject(text), body["state"] as? String == "A",
           body["write_attempted"] as? Bool == true, body["before_visible"] as? Bool != desired,
           body["after_visible"] as? Bool == desired,
           let observed = await navigation.approvedVisibility(expectedTransport: binding.transport,
               stoppingWhen: { [self] in stop(runtime: runtime) }), observed.0 == desired {
            if desired {
                guard let mixer = observed.1, let verifiedMixer = navigation.revealedMixer,
                      CFEqual(mixer, verifiedMixer) else { return result }
            }
            ownedVisibility = desired; ownedMixer = observed.1
        }
        if transferredFocus != nil, ownedVisibility != false {
            guard let original = binding.focus,
                  let visible = await navigation.approvedVisibility(expectedTransport: binding.transport,
                      stoppingWhen: { [self] in stop(runtime: runtime) }), visible.0,
                  await navigation.moveApprovedFocus(to: original, stoppingWhen: { [self] in stop(runtime: runtime) })
            else { return focusFailure() }
            transferredFocus = nil
        }
        return result
    }

    static func includeCompensationChecks(_ checks: [Int: String], in body: inout [String: Any]) {
        guard !checks.isEmpty, var steps = body["steps"] as? [[String: Any]] else { return }
        for i in steps.indices {
            guard let index = steps[i]["step_index"] as? Int, let check = checks[index],
                  var compensation = steps[i]["compensation"] as? [String: Any],
                  compensation["disposition"] as? String != "verified" else { continue }
            compensation["check"] = check
            steps[i]["compensation"] = compensation
        }
        body["steps"] = steps
    }

    /// A final observation only. Never select, navigate or renew a binding here.
    func includingView(_ proposed: SagaJournal.StoredOutcome) -> SagaJournal.StoredOutcome {
        let result = includingStop(proposed)
        guard var body = decodedJSONObject(result.body) else { return result }
        // A name may be typed by now, and reading AXHelp ends that (#1079).
        body["view"] = AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { false })) { observedView() }
        if let mixerScroll { body.merge(AccessibilityChannel.scrollFields(mixerScroll)) { _, new in new } }
        Self.includeCompensationChecks(compensationChecks, in: &body)
        var missing = unverifiedMixer
        AuxBus.includeUnverified(unverifiedStrips, in: &missing)
        AuxBus.reportUnverified(missing, into: &body)
        if savedDuringUndo { body["saved_during_undo"] = true }
        return .init(body: HonestContract.jsonString(body), isError: result.isError, auxReceipt: result.auxReceipt)
    }

    private func observedView() -> [String: String] {
        let capture = renameCapture ?? outputTask?.capture ?? inputTask?.capture ?? sendTask?.capture
        let presentation = mixerTask?.binding ?? sortTask?.binding ?? capture?.freshPopulation?.presentationBinding
        let tracks = capture?.tracks ?? sortTask?.rows ?? []
        let first = tracks.first?.physicalBinding
        var view = ["selection": "unread", "mixer_visible": "unread"]
        if let window = presentation?.window ?? first?.window,
           let runtime = presentation?.runtime ?? first?.runtime,
           ExactTrackNameAdapter.operationPermitted(),
           AccessibilityChannel.document(of: window, runtime: runtime) == document {
            if let before = mixerTask?.before ?? capture?.freshPopulation?.presentationObservation?.mixerVisible,
               let visible = AccessibilityChannel.mixerVisibility(in: window, runtime: runtime) {
                view["mixer_visible"] = visible != before ? "changed" : (ownedVisibility == before ? "restored" : "unchanged")
            }
            if !tracks.isEmpty, tracks.allSatisfy({ $0.selectionReadback != nil }),
               case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime),
               !headers.isEmpty {
                let flags: [Bool] = headers.compactMap { AXHelpers.getAttribute($0, kAXSelectedAttribute as String, runtime: runtime.ax) }
                let original = tracks.filter { $0.selectionReadback == true }
                let expected = original.compactMap { row in
                    capture?.issued?.byTrackIndex[row.id].flatMap { renewedHeaders[$0.rawValue] } ?? row.physicalBinding?.header
                }
                if flags.count == headers.count, expected.count == original.count {
                    let selected = zip(headers, flags).compactMap { $0.1 ? $0.0 : nil }
                    let same = selected.count == expected.count && expected.allSatisfy { prior in
                        selected.contains { CFEqual($0, prior) }
                    }
                    view["selection"] = same ? (selectionMoved ? "restored" : "unchanged") : "changed"
                }
            }
        }
        return view
    }

    // Preserve the Saga's own disposition. The nested native receipt describes
    // what happened at creation, never a claim about what still exists on replay.
    func includingAllocation(_ proposed: SagaJournal.StoredOutcome) async -> SagaJournal.StoredOutcome {
        guard outputTask?.creationBus != nil, let key = allocationKey else {
            guard !unreadAllocationPeers.isEmpty || !colorGoals.isEmpty || movedOrder != nil || !leftoverStrips.isEmpty,
                  var body = decodedJSONObject(proposed.body) else { return proposed }
            if !unreadAllocationPeers.isEmpty { body["unread_peers"] = unreadAllocationPeers.sorted() }
            if !colorGoals.isEmpty || !layoutRowIDs.isEmpty { body["saves"] = saves }
            if movedOrder != nil || !leftoverStrips.isEmpty { body["leftover_strips"] = leftoverStrips }
            return .init(body: HonestContract.jsonString(body), isError: proposed.isError)
        }
        return await Self.withAuxEvidence(proposed, journal: journal, key: key, unread: unreadAllocationPeers.sorted())
    }

    static func withAuxEvidence(_ result: SagaJournal.StoredOutcome, journal: SagaJournal,
                                key: String, unread: [Int] = []) async -> SagaJournal.StoredOutcome {
        guard case .completed(let outcome)? = await journal.record(for: key),
              let fields = decodedJSONObject(outcome.body),
              fields["operation"] as? String == "mixer.ensure_aux_bus_verified",
              fields["idempotency_key"] as? String == key,
              var body = decodedJSONObject(result.body) else { return result }
        body["aux_lifecycle"] = fields
        if !unread.isEmpty { body["unread_peers"] = unread }
        // A later, standalone removal uses the same receipt and journal key.
        // Only the inverse invoked by this repair belongs in its history.
        let removalKey = "remove_" + key
        if fields["receipt"] as? String == key,
           case .completed(let inverse)? = await journal.record(for: removalKey),
           let removal = decodedJSONObject(inverse.body),
           removal["operation"] as? String == "mixer.remove_aux_bus_verified",
           removal["repair_compensation"] as? Bool == true,
           removal["receipt"] as? String == key, removal["idempotency_key"] as? String == removalKey {
            body["aux_compensation"] = removal
        }
        return .init(body: HonestContract.jsonString(body), isError: result.isError)
    }

    static func apply(request: ApplyRequest, dependencies: HandlerDependencies) async -> CallTool.Result {
        let id = request.planID, digest = request.digest, key = request.key
        if let replay = await dependencies.sagaJournal.canonicalReplay(key: key, planID: id, digest: digest) {
            switch replay {
            case .completed(let outcome):
                if let checkpoint = outcome.checkpoint, checkpoint.approval.cache === dependencies.cache,
                   checkpoint.approval.registry === dependencies.targetRegistry {
                    return await execute(checkpoint.approval, dependencies: dependencies)
                }
                let duplicate = SagaWire.duplicateOutcome(outcome)
                return toolTextResult(duplicate.body, isError: duplicate.isError)
            case .conflict: return SagaWire.idempotencyConflict(key)
            case .outcomeEvicted(let terminal): return SagaWire.outcomeUnavailable(key, terminal: terminal)
            default: return SagaWire.scopedStateC(.sagaInProgress,
                hint: "This immutable plan key is already running, cancelling or cancelled; it cannot be re-executed.",
                extras: ["idempotency_key": key, "write_attempted": false])
            }
        }
        guard let approval = await retained(id: id, digest: digest, key: key, cache: dependencies.cache,
            registry: dependencies.targetRegistry, journal: dependencies.sagaJournal) else {
            let refused = toolStateCResult(.staleTargetReference,
                hint: "The exact retained plan, required native goal evidence, or its original project is unavailable; no replacement plan was generated.",
                extras: ["write_attempted": false, "verified": false])
            let stored = SagaWire.storedOutcome(
                from: refused,
                finalDisposition: .refusedBeforeWrite
            )
            return toolTextResult(stored.body, isError: stored.isError)
        }
        return await execute(approval, dependencies: dependencies)
    }

    private static func execute(_ approval: ApprovedSessionRepair, dependencies: HandlerDependencies) async -> CallTool.Result {
        if let task = approval.outputTask, let bus = task.creationBus,
           let snapshot = task.capture.targetSnapshot, await dependencies.targetRegistry.currentSnapshot == snapshot,
           AccessibilityChannel.document(of: task.pair.track.window, runtime: task.pair.track.runtime) == approval.document,
           let current = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: task.pair.strip.mixer,
               runtime: task.pair.track.runtime.ax),
           current.strips.contains(where: { element in
               let route = AccessibilityChannel.routing(of: element, runtime: task.pair.track.runtime.ax)
               return route.inputBus == bus || route.feeds(bus)
           }) {
            let refusal = toolStateCResult(.staleSnapshot, hint: "An approved free bus is now occupied.",
                extras: ["reason": "allocation_bus_occupied", "bus": bus, "write_attempted": false])
            let stored = SagaWire.storedOutcome(from: refusal, finalDisposition: .refusedBeforeWrite)
            return toolTextResult(approval.includingView(stored).body, isError: true)
        }
        // Admit another name only while a full write/read budget remains.
        // The journal keeps the verified prefix when the 60s work slice ends.
        var deadline = dependencies.sagaLifecycleDeadline
        if approval.isNameBatch {
            let limit = ContinuousClock.now.advanced(by: .seconds(60 + (approval.plan.steps.map(stepBudget).max() ?? nameStepBudget)))
            deadline = min(deadline ?? limit, limit)
        }
        return await SystemDispatcher.handle(command: "saga_execute", params: [:], router: dependencies.router,
            cache: dependencies.cache, targetRegistry: dependencies.targetRegistry,
            dialogPresent: dependencies.dialogPresent, sagaJournal: dependencies.sagaJournal,
            mutationGate: dependencies.mutationGate, sagaRefreshAfterWrite: {},
            sagaLifecycleDeadline: deadline, approvedSessionRepair: approval)
    }
}
