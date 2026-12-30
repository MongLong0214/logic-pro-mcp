import Foundation
import Testing
@testable import LogicProMCP

@Suite("RoutingGraphTests")
struct RoutingGraphTests {
    @Test(arguments: [.noOutput, .physicalOutput] as [RoutingOutputClassification],
          ["contradiction", "physical_output", "send_only", "disconnected"])
    func nonBusOutputPathEvidenceCannotHideAContradictoryMainEdge(
        _ classification: RoutingOutputClassification, _ kind: String
    ) {
        let source = RoutingNode(id: "track-1", kind: .track, displayName: "Same",
            busNumber: nil, targetRef: sourceRef, outputClassification: classification)
        let output = RoutingNode(id: "output-1", kind: .output, displayName: "Stereo Out",
            busNumber: nil, targetRef: nil)
        var nodes = [source, busNode(1)]
        var edges: [RoutingEdge] = []
        if kind == "contradiction" {
            edges.append(assignment(.mainOutput, source: source.id, destination: "bus-1"))
        } else if kind == "physical_output" {
            nodes.append(output)
            edges.append(assignment(.mainOutput, source: source.id, destination: output.id))
        }
        if kind != "disconnected" {
            edges.append(sendEdge(send(slot: 0, bus: 1, level: 0), destination: "bus-1"))
        }
        let candidate = graph(nodes: nodes, edges: edges)
        let expected: RoutingPathState = ["contradiction", "physical_output"].contains(kind) ? .unverified
            : kind == "disconnected" ? .disconnected : .connected
        let decision = evaluate(
            request(physicalSlot: 1, destinationBusNumber: 1),
            against: candidate
        )

        #expect(routingPath(from: sourceRef, to: "bus-1", in: candidate) == expected)
        if kind == "contradiction" || (classification == .noOutput && kind == "physical_output") {
            #expect(!decision.allowed)
            #expect(decision.rejections == [
                .partialGraphUnsafe(
                    reason: "source output classification contradicts its main-output edge"
                ),
            ])
        } else {
            #expect(decision.allowed)
            #expect(decision.rejections.isEmpty)
        }
        #expect(!decision.writeAttempted)
    }

    @Test func busOutputClassificationRequiresBusDestinationBeforeWrite() {
        let source = RoutingNode(
            id: "track-1",
            kind: .track,
            displayName: "Vocal",
            busNumber: nil,
            targetRef: sourceRef,
            outputClassification: .bus
        )
        let output = RoutingNode(
            id: "output-1",
            kind: .output,
            displayName: "Stereo Out",
            busNumber: nil,
            targetRef: nil
        )
        let bus = busNode(1)
        let contradictory = graph(
            nodes: [source, output, bus],
            edges: [assignment(.mainOutput, source: source.id, destination: output.id)]
        )

        #expect(contradictory.isConsistent)
        let refused = evaluate(
            request(physicalSlot: 1, destinationBusNumber: 1),
            against: contradictory
        )
        #expect(!refused.allowed)
        #expect(refused.rejections == [
            .partialGraphUnsafe(
                reason: "source output classification contradicts its main-output edge"
            ),
        ])
        #expect(!refused.writeAttempted)

        let busToBus = graph(
            nodes: [source, bus],
            edges: [assignment(.mainOutput, source: source.id, destination: bus.id)]
        )
        let allowed = evaluate(
            request(physicalSlot: 1, destinationBusNumber: 1),
            against: busToBus
        )
        #expect(busToBus.isConsistent)
        #expect(allowed.allowed)
        #expect(allowed.rejections.isEmpty)
        #expect(!allowed.writeAttempted)
    }

    @Test(arguments: [nil, -1, 0, 257] as [Int?])
    func completeGraphsRejectInvalidLogicalBusNumbers(_ number: Int?) {
        let bus = RoutingNode(id: "invalid-bus", kind: .bus, displayName: "Bus",
            busNumber: number, targetRef: destinationRef(1))
        let candidate = graph(nodes: [trackNode, bus],
            edges: [assignment(.mainOutput, source: "track-1", destination: bus.id)])

        #expect(!candidate.isConsistent)
        let decision = evaluate(request(physicalSlot: 1, destinationBusNumber: number), against: candidate)
        #expect(!decision.allowed)
        #expect(decision.rejections.contains(.partialGraphUnsafe(reason: "routing graph is incomplete or inconsistent")))
        #expect(!decision.writeAttempted)
        #expect(routingPath(from: sourceRef, to: bus.id, in: candidate) == .unverified)
        #expect(routingConnectionIntroducesCycle(from: "track-1", to: bus.id, in: candidate) == nil)
    }

    @Test(arguments: [false, true])
    func splitLogicalBusCannotHideAFeedbackPath(_ reversed: Bool) {
        // Matching the requested bus by reference alone would miss its return via the other ID.
        let alias = RoutingNode(id: "alias", kind: .bus, displayName: "Other",
            busNumber: 1, targetRef: TargetReference(rawValue: "mix_alias"))
        let nodes = reversed ? [alias, trackNode, busNode(1)] : [trackNode, busNode(1), alias]
        let input = assignment(.inputAssignment, source: alias.id, destination: trackNode.id)
        let candidate = graph(nodes: nodes, edges: [input])
        let proposed = graph(nodes: nodes, edges: [
            input, assignment(.mainOutput, source: trackNode.id, destination: "bus-1")
        ])

        #expect(!candidate.isConsistent)
        #expect(routingConnectionIntroducesCycle(from: trackNode.id, to: "bus-1", in: candidate) == nil)
        #expect(routingIntroducesCycle(before: candidate, after: proposed) == nil)
        #expect(routingPath(from: sourceRef, to: alias.id, in: proposed) == .unverified)
        let decision = evaluate(request(), against: candidate)
        #expect(!decision.allowed)
        #expect(!decision.writeAttempted)
        #expect(decision.rejections.contains(.partialGraphUnsafe(reason: "routing graph is incomplete or inconsistent")))
    }

    @Test(arguments: [false, true])
    func auxReferenceCannotBypassTheBusReturn(_ includeNumber: Bool) {
        let auxRef = TargetReference(rawValue: "mix_return")
        let aux = RoutingNode(id: "aux", kind: .aux, displayName: "Return", busNumber: 1, targetRef: auxRef)
        let nodes = [trackNode, busNode(1), aux]
        let inputs = [
            assignment(.inputAssignment, source: "bus-1", destination: trackNode.id),
            assignment(.inputAssignment, source: "bus-1", destination: aux.id),
        ]
        let candidate = graph(nodes: nodes, edges: inputs)
        #expect(candidate.isConsistent)
        let number = includeNumber ? 1 : nil
        let logical = evaluate(request(destinationBusNumber: number, destinationRef: destinationRef(1)),
            against: candidate)
        #expect(logical.rejections == [.cycleIntroduced])
        let receiver = evaluate(request(destinationBusNumber: number, destinationRef: auxRef), against: candidate)
        #expect(!receiver.allowed)
        #expect(!receiver.writeAttempted)
        #expect(receiver.rejections == [.unknownDestination])

        let send = SendEdge(sourceTrackRef: sourceRef, physicalSlot: 0, destinationBusNumber: number,
            destinationRef: auxRef, displayedName: "Return", level: nil, mode: nil, enabled: true)
        let recorded = graph(nodes: nodes, edges: inputs + [sendEdge(send, destination: aux.id)])
        #expect(!recorded.isConsistent)
        #expect(routingPath(from: sourceRef, to: aux.id, in: recorded) == .unverified)
    }

    @Test(arguments: ["missing", "unclassified", "unread", "wrong_kind", "feedback", "safe", "no_output"])
    func busReturnRequiresItsOwnOutputEdge(_ route: String) throws {
        let classification: RoutingOutputClassification? = switch route {
        case "unclassified": .unclassified
        case "unread": nil
        case "no_output": .noOutput
        default: .bus
        }
        let receiver = RoutingNode(id: "receiver", kind: .aux, displayName: "Return",
            busNumber: nil, targetRef: nil, outputClassification: classification)
        let output = RoutingNode(id: "output", kind: .output, displayName: "Output", busNumber: nil, targetRef: nil)
        let nodes = [trackNode, busNode(1), busNode(2), busNode(3), receiver, output]
        var edges = [
            assignment(.inputAssignment, source: "bus-1", destination: receiver.id),
            assignment(.inputAssignment, source: "bus-2", destination: trackNode.id),
        ]
        if route == "feedback" || route == "safe" || route == "wrong_kind" {
            let destination = route == "wrong_kind" ? output.id : (route == "feedback" ? "bus-2" : "bus-3")
            edges.append(assignment(.mainOutput, source: receiver.id, destination: destination))
        }
        let before = graph(nodes: nodes, edges: edges)
        let after = graph(nodes: nodes, edges: edges + [
            assignment(.mainOutput, source: trackNode.id, destination: "bus-1"),
        ])
        let decision = evaluate(request(), against: before)
        let path = routingPath(from: sourceRef, to: "bus-2", in: after)
        let cycle = routingIntroducesCycle(before: before, after: after)
        #expect(!decision.writeAttempted)
        if ["missing", "unclassified", "unread", "wrong_kind"].contains(route) {
            #expect(!decision.allowed)
            #expect(path == .unverified)
            #expect(cycle == nil)
            #expect(routingConnectionIntroducesCycle(from: trackNode.id, to: "bus-1", in: before) == nil)
        } else {
            let feedback = route == "feedback"
            #expect(decision.allowed == !feedback)
            #expect(path == (feedback ? .connected : .disconnected))
            let detected = try #require(cycle as Bool?)
            if feedback { #expect(detected) } else { #expect(!detected) }
        }
    }

    @Test func unrelatedMissingOutputDoesNotHideProvenFeedback() {
        let receiver = RoutingNode(id: "receiver", kind: .aux, displayName: "Return",
            busNumber: nil, targetRef: nil, outputClassification: .unclassified)
        let unrelated = RoutingNode(id: "other", kind: .aux, displayName: "Other",
            busNumber: nil, targetRef: nil, outputClassification: .bus)
        let nodes = [trackNode, busNode(1), busNode(2), busNode(3), receiver, unrelated]
        let edges = [
            assignment(.inputAssignment, source: "bus-1", destination: receiver.id),
            assignment(.mainOutput, source: receiver.id, destination: "bus-2"),
            assignment(.inputAssignment, source: "bus-2", destination: trackNode.id),
            assignment(.inputAssignment, source: "bus-3", destination: unrelated.id),
        ]
        let before = graph(nodes: nodes, edges: edges)
        let after = graph(nodes: nodes, edges: edges + [
            assignment(.mainOutput, source: trackNode.id, destination: "bus-1"),
        ])
        #expect(routingPath(from: sourceRef, to: "bus-2", in: after) == .connected)
        let introduced = routingIntroducesCycle(before: before, after: after)
        let connection = routingConnectionIntroducesCycle(from: trackNode.id, to: "bus-1", in: before)
        if let introduced { #expect(introduced) } else { Issue.record("Lost the proven cycle in the proposed graph") }
        if let connection { #expect(connection) } else { Issue.record("Lost the proven return path") }
        #expect(evaluate(request(), against: before).rejections.contains(.cycleIntroduced))
    }

    @Test(arguments: [false, true], [false, true])
    func intermediateReturnIdentityMustBeUnambiguous(sharedReference: Bool, reverse: Bool) throws {
        let receiver = TargetReference(rawValue: "mix_receiver")
        let inlet = RoutingNode(id: "inlet", kind: .aux, displayName: "Return",
            busNumber: nil, targetRef: receiver, outputClassification: .noOutput)
        let outlet = RoutingNode(id: "outlet", kind: .aux, displayName: "Return",
            busNumber: nil, targetRef: sharedReference ? receiver : TargetReference(rawValue: "mix_other"))
        let trackNode = RoutingNode(id: "track-1", kind: .track, displayName: "Vocal", busNumber: nil,
            targetRef: sourceRef, outputClassification: .noOutput)
        var nodes = [trackNode, busNode(1), busNode(2), inlet, outlet]
        if reverse { nodes.reverse() }
        let edges = [
            assignment(.inputAssignment, source: "bus-1", destination: inlet.id),
            assignment(.mainOutput, source: outlet.id, destination: "bus-2"),
            assignment(.inputAssignment, source: "bus-2", destination: trackNode.id),
        ]
        let before = graph(nodes: nodes, edges: edges)
        let added = sendEdge(send(slot: 0, bus: 1, level: 0.5), destination: "bus-1")
        let after = graph(nodes: nodes, edges: edges + [added])
        let decision = evaluate(request(), against: before)
        let cycle = routingConnectionIntroducesCycle(from: trackNode.id, to: "bus-1", in: before)
        let delta = routingIntroducesCycle(before: before, after: after)
        let path = routingPath(from: sourceRef, to: "bus-2", in: after)
        #expect(!decision.writeAttempted)
        if sharedReference {
            #expect(!decision.allowed)
            #expect(decision.rejections == [.partialGraphUnsafe(reason: "routing cycle evidence unavailable")])
            #expect(cycle == nil)
            #expect(delta == nil)
            let known = graph(nodes: [trackNode, busNode(1)], edges: [])
            #expect(routingIntroducesCycle(before: known, after: after) == nil)
            #expect(routingIntroducesCycle(before: before, after: known) == nil)
            #expect(path == .unverified)
        } else {
            #expect(decision.allowed)
            let wouldCycle = try #require(cycle as Bool?)
            let introduced = try #require(delta as Bool?)
            #expect(!wouldCycle)
            #expect(!introduced)
            #expect(path == .disconnected)
        }
    }

    @Test func oneLogicalBusCanStillFeedSeveralReceivers() throws {
        let a = RoutingNode(id: "a", kind: .aux, displayName: "Return", busNumber: 1, targetRef: nil)
        let b = RoutingNode(id: "b", kind: .aux, displayName: "Return", busNumber: 1, targetRef: nil)
        let candidate = graph(nodes: [trackNode, busNode(1), a, b], edges: [
            assignment(.inputAssignment, source: "bus-1", destination: a.id),
            assignment(.inputAssignment, source: "bus-1", destination: b.id),
            assignment(.mainOutput, source: trackNode.id, destination: "bus-1")
        ])
        #expect(candidate.isConsistent)
        let byNumber = evaluate(request(destinationRef: nil), against: candidate)
        #expect(byNumber.allowed)
        #expect(!byNumber.writeAttempted)
        #expect(routingPath(from: sourceRef, to: a.id, in: candidate) == .connected)
        #expect(routingPath(from: sourceRef, to: b.id, in: candidate) == .connected)
        let cycle = try #require(routingConnectionIntroducesCycle(from: b.id, to: "bus-1", in: candidate))
        #expect(cycle)
    }

    @Test(arguments: [1, 256])
    func completeGraphsAcceptLogicalBusRangeBoundaries(_ number: Int) throws {
        let bus = busNode(number)
        let candidate = graph(nodes: [trackNode, bus],
            edges: [assignment(.mainOutput, source: "track-1", destination: bus.id)])

        #expect(candidate.isConsistent)
        let decision = evaluate(request(physicalSlot: 1, destinationBusNumber: number,
            destinationRef: destinationRef(number)), against: candidate)
        #expect(decision.allowed)
        #expect(!decision.writeAttempted)
        #expect(routingPath(from: sourceRef, to: bus.id, in: candidate) == .connected)
        let introducesCycle = try #require(routingConnectionIntroducesCycle(from: "track-1", to: bus.id, in: candidate))
        #expect(!introducesCycle)
    }

    @Test func partialGraphsPreserveUnresolvedLogicalBusEvidence() {
        let bus = RoutingNode(id: "unresolved-bus", kind: .bus, displayName: "Bus",
            busNumber: nil, targetRef: destinationRef(1))
        let candidate = graph(complete: false, partialReason: "bus number unread",
            nodes: [trackNode, bus], edges: [])

        #expect(candidate.isConsistent)
        let decision = evaluate(request(physicalSlot: 1, destinationBusNumber: nil), against: candidate)
        #expect(!decision.allowed)
        #expect(decision.rejections == [.partialGraphUnsafe(reason: "bus number unread")])
        #expect(!decision.writeAttempted)
        #expect(routingPath(from: sourceRef, to: bus.id, in: candidate) == .unverified)
        #expect(routingConnectionIntroducesCycle(from: "track-1", to: bus.id, in: candidate) == nil)
    }

    @Test(arguments: ["replacement", "empty_slot", "existing", "acyclic", "ambiguous", "ambiguous_acyclic", "partial"])
    func standaloneSendGateRefusesNewCyclesAndAmbiguousSources(_ change: String) {
        let aux = RoutingNode(id: "aux", kind: .aux, displayName: "Same", busNumber: nil, targetRef: nil,
            outputClassification: change == "acyclic" || change == "ambiguous_acyclic" ? .noOutput : nil)
        var ns = [trackNode, busNode(1), busNode(2), aux]
        var es = [assignment(.inputAssignment, source: "bus-1", destination: "aux")]
        if change != "acyclic" && change != "ambiguous_acyclic" { es.append(assignment(.mainOutput, source: "aux", destination: "track-1")) }
        let oldBus = change == "existing" ? 1 : 2
        es.append(sendEdge(send(slot: 0, bus: oldBus, level: 0.5), destination: "bus-\(oldBus)"))
        if change == "ambiguous" || change == "ambiguous_acyclic" {
            ns.append(RoutingNode(id: "alias", kind: .track, displayName: "Same", busNumber: nil, targetRef: sourceRef))
        }
        let candidate = graph(complete: change != "partial", partialReason: change == "partial" ? "unread" : nil,
            nodes: ns, edges: es)
        #expect(candidate.isConsistent)
        let decision = evaluate(request(physicalSlot: change == "empty_slot" ? 1 : 0,
            replaceExisting: change != "empty_slot"), against: candidate)
        if change == "existing" || change == "acyclic" {
            #expect(decision.allowed)
            #expect(decision.rejections.isEmpty)
        } else {
            #expect(!decision.allowed)
            if change == "ambiguous" || change == "ambiguous_acyclic" {
                #expect(decision.rejections == [.sourceAmbiguous])
            } else if change == "partial" {
                #expect(decision.rejections == [.partialGraphUnsafe(reason: "unread")])
            } else { #expect(decision.rejections == [.cycleIntroduced]) }
        }
        #expect(!decision.writeAttempted)
    }

    @Test(arguments: ["new_cycle", "self_loop", "existing", "removal", "scalar", "acyclic", "partial", "inconsistent", "cross_capture"])
    func structuralCycleChangesRequireBoundEvidenceWithoutRewritingExistingLoops(_ change: String) throws {
        let aux = RoutingNode(id: "aux", kind: .aux, displayName: "Same", busNumber: nil, targetRef: nil,
            outputClassification: change == "acyclic" ? .noOutput : nil)
        let forward = assignment(.inputAssignment, source: "bus-1", destination: "aux")
        let back = assignment(.mainOutput, source: "aux", destination: "bus-1")
        var baseEdges = change == "existing" || change == "removal" || change == "scalar" ? [forward, back] : [forward]
        if change == "scalar" { baseEdges.append(sendEdge(send(slot: 0, bus: 1, level: -17.25), destination: "bus-1")) }
        let before = graph(nodes: [trackNode, busNode(1), aux], edges: baseEdges)
        var afterEdges = baseEdges
        switch change {
        case "new_cycle": afterEdges.append(back)
        case "self_loop": afterEdges.append(assignment(.mainOutput, source: "aux", destination: "aux"))
        case "removal": afterEdges.removeAll { $0 == back }
        case "scalar":
            // The send shares an existing connection, so its scalar metadata cannot add a cycle.
            afterEdges.removeAll { $0.kind == .send }
            afterEdges.append(sendEdge(send(slot: 0, bus: 1, level: 0), destination: "bus-1"))
        case "acyclic": afterEdges.append(assignment(.mainOutput, source: "track-1", destination: "bus-1"))
        case "inconsistent": afterEdges.append(assignment(.mainOutput, source: "missing", destination: "bus-1"))
        default: break
        }
        let candidate = graph(complete: change != "partial", partialReason: change == "partial" ? "unread" : nil,
            nodes: before.nodes, edges: afterEdges)
        let after = change == "cross_capture" ? RoutingGraph(projectReference: candidate.projectReference,
            projectEpoch: candidate.projectEpoch, complete: candidate.complete, partialReason: candidate.partialReason,
            nodes: candidate.nodes, edges: candidate.edges, provenance: candidate.provenance,
            snapshotId: "other_capture", coverage: candidate.coverage) : candidate
        let result = routingIntroducesCycle(before: before, after: after)
        if ["partial", "inconsistent", "cross_capture"].contains(change) { #expect(result == nil) }
        else {
            let known = try #require(result as Bool?)
            if change == "new_cycle" || change == "self_loop" { #expect(known) }
            else { #expect(!known) }
        }
    }

    @Test func partialGraphNeverReportsCompleteAndConsistencyRejectsContradiction() {
        let partial = graph(complete: false, partialReason: "mixer scan interrupted")
        let contradictory = graph(complete: true, partialReason: "missing aux strips")

        #expect(!partial.complete)
        #expect(partial.isConsistent)
        #expect(!contradictory.isConsistent)
    }

    @Test func occupiedSlotWithoutReplacementRejectsWithoutWriteAttempt() {
        let decision = evaluate(request(), against: graph())

        #expect(!decision.allowed)
        #expect(decision.rejections == [.slotOccupied(slot: 0)])
        #expect(!decision.writeAttempted)
    }

    @Test func occupiedSlotWithReplacementIsAllowed() {
        let decision = evaluate(request(replaceExisting: true), against: graph())

        #expect(decision.allowed)
        #expect(decision.rejections.isEmpty)
    }

    @Test func staleEpochRejectsWithoutWriteAttempt() {
        let decision = evaluate(request(expectedProjectEpoch: 6), against: graph())

        #expect(!decision.allowed)
        #expect(decision.rejections.contains(.staleGraph(expected: 6, actual: 7)))
        #expect(!decision.writeAttempted)
    }

    @Test func duplicateAuxNamesResolveByBusNumberAndNameOnlyRejects() {
        let duplicateNameGraph = graph(
            nodes: [
                trackNode,
                RoutingNode(id: "bus-1", kind: .bus, displayName: "Reverb", busNumber: 1, targetRef: destinationRef(1)),
                RoutingNode(id: "bus-2", kind: .bus, displayName: "Reverb", busNumber: 2, targetRef: destinationRef(2)),
            ],
            edges: []
        )

        let distinguished = evaluate(
            request(physicalSlot: 1, destinationBusNumber: 2, destinationRef: destinationRef(2)),
            against: duplicateNameGraph
        )
        let nameOnly = evaluate(
            request(physicalSlot: 1, destinationBusNumber: nil, destinationRef: nil),
            against: duplicateNameGraph
        )

        #expect(distinguished.allowed)
        #expect(nameOnly.rejections.contains(.destinationNotBusDistinguished))
        #expect(!nameOnly.writeAttempted)
    }

    @Test func partialGraphRejectsWithoutWriteAttempt() {
        let decision = evaluate(
            request(replaceExisting: true),
            against: graph(complete: false, partialReason: "send slots unreadable")
        )

        #expect(decision.rejections.contains(.partialGraphUnsafe(reason: "send slots unreadable")))
        #expect(!decision.writeAttempted)
    }

    @Test func unknownDestinationBusRejectsWithoutWriteAttempt() {
        let decision = evaluate(
            request(physicalSlot: 1, destinationBusNumber: 99, destinationRef: nil),
            against: graph(edges: [])
        )

        #expect(decision.rejections.contains(.unknownDestination))
        #expect(!decision.writeAttempted)
    }

    @Test func missingSourceAndOutOfRangeSlotRejectWithoutWriteAttempt() {
        let decision = evaluate(
            RoutingWriteRequest(
                sourceTrackRef: TargetReference(rawValue: "trk_missing"),
                physicalSlot: 12,
                destinationBusNumber: 1,
                destinationRef: destinationRef(1),
                expectedProjectEpoch: 7
            ),
            against: graph()
        )

        #expect(decision.rejections.contains(.slotOutOfRange(slot: 12)))
        #expect(decision.rejections.contains(.sourceNotFound))
        #expect(!decision.writeAttempted)
    }

    @Test func observedSendsFollowTheirControlsAcrossPaddingAndRefuseAmbiguity() throws {
        let b = FakeAXRuntimeBuilder()
        func edge(_ ordinal: Int, _ bus: Int, _ id: Int) -> RoutingEdge {
            let control = AXLogicProElements.AssignedSendMenuControl(ordinal: ordinal, group: b.element(id),
                list: b.element(id + 1), bypass: b.element(id + 2), sourcePath: [b.element(1)], parentProxy: b.element(2))
            return .init(kind: .send, source: "mix_a", destination: "bus_\(bus)", send: nil,
                provenance: .axSendMenuCheckmark, observedSendOrdinal: ordinal, sendWitness: .init(control: control))
        }
        let old = edge(1, 1, 10), new = edge(2, 2, 10)
        let before = graph(edges: [old])
        let diff = routingDiff(before: before, after: graph(edges: [new]))
        #expect(diff.observedSendChanges == [.init(before: old, after: new)])
        #expect(diff.ambiguousSendSources.isEmpty)
        for rows in [[new, new], [edge(1, 2, 20)], [try JSONDecoder().decode(RoutingEdge.self, from: JSONEncoder().encode(new))]] {
            let ambiguous = routingDiff(before: before, after: graph(edges: rows))
            #expect(ambiguous.observedSendChanges.isEmpty)
            #expect(ambiguous.ambiguousSendSources == ["mix_a"])
        }
    }

    @Test func graphDiffDetectsAddedRemovedAndChangedSends() {
        let unchanged = send(slot: 3, bus: 1, level: 0.25)
        let changedBefore = send(slot: 0, bus: 1, level: 0.5)
        let changedAfter = send(slot: 0, bus: 1, level: 0.75)
        let removed = send(slot: 1, bus: 1, level: 0.1)
        let added = send(slot: 2, bus: 2, level: 0.9)
        let before = graph(edges: [
            sendEdge(changedBefore, destination: "bus-1"),
            sendEdge(removed, destination: "bus-1"),
            sendEdge(unchanged, destination: "bus-1"),
        ])
        let after = graph(
            nodes: [trackNode, busNode(1), busNode(2)],
            edges: [
                sendEdge(changedAfter, destination: "bus-1"),
                sendEdge(added, destination: "bus-2"),
                sendEdge(unchanged, destination: "bus-1"),
            ]
        )

        let diff = routingDiff(before: before, after: after)

        #expect(diff.addedSends == [added])
        #expect(diff.removedSends == [removed])
        #expect(diff.changedSends == [SendChange(before: changedBefore, after: changedAfter)])
        #expect(diff.inputChanges.isEmpty)
        #expect(diff.outputChanges.isEmpty)
    }

    private func inputReceiverGraph(_ edges: [RoutingEdge]) -> RoutingGraph {
        let receivers = ["receiver-a", "receiver-b"].map {
            RoutingNode(id: $0, kind: .aux, displayName: "Same", busNumber: nil, targetRef: nil, outputClassification: .noOutput)
        }
        let result = graph(nodes: [busNode(1), busNode(2)] + receivers, edges: edges)
        #expect(result.isConsistent, "The fanout counterexample must be a valid graph")
        return result
    }

    @Test(arguments: [false, true])
    func inputDiffRetainsMultipleReceiversOnOneBus(reversed: Bool) {
        let first = assignment(.inputAssignment, source: "bus-1", destination: "receiver-a")
        let second = assignment(.inputAssignment, source: "bus-1", destination: "receiver-b")
        let rows = reversed ? [second, first] : [first, second]
        let removed = routingDiff(before: inputReceiverGraph(rows), after: inputReceiverGraph([second]))
        #expect(removed.inputChanges == [.init(before: first, after: nil)])
        let added = routingDiff(before: inputReceiverGraph([second]), after: inputReceiverGraph(rows))
        #expect(added.inputChanges == [.init(before: nil, after: first)])
        #expect(removed.outputChanges.isEmpty && added.outputChanges.isEmpty)
    }

    @Test(arguments: [false, true])
    func completeGraphRefusesCompetingInputsForOneReceiver(duplicate: Bool) {
        let first = assignment(.inputAssignment, source: "bus-1", destination: "receiver-a")
        let second = assignment(.inputAssignment, source: duplicate ? "bus-1" : "bus-2", destination: "receiver-a")
        let valid = inputReceiverGraph([first])
        let control = graph(nodes: [trackNode] + valid.nodes, edges: [first])
        #expect(control.isConsistent)
        #expect(evaluate(request(replaceExisting: true), against: control).allowed)
        let invalid = graph(nodes: control.nodes, edges: [first, second])
        #expect(!invalid.isConsistent)
        let refused = evaluate(request(replaceExisting: true), against: invalid)
        #expect(!refused.allowed)
        #expect(refused.rejections.contains(.partialGraphUnsafe(reason: "routing graph is incomplete or inconsistent")))
        #expect(!refused.writeAttempted)
    }

    @Test func completeGraphRefusesCompetingMainOutputsForOneSource() {
        let first = assignment(.mainOutput, source: trackNode.id, destination: "bus-1")
        let competing = assignment(.mainOutput, source: trackNode.id, destination: "bus-2")
        let singleOutput = graph(nodes: [trackNode, busNode(1), busNode(2)], edges: [first])
        #expect(singleOutput.isConsistent)
        #expect(evaluate(request(), against: singleOutput).allowed)

        let peer = RoutingNode(
            id: "track-2",
            kind: .track,
            displayName: "Peer",
            busNumber: nil,
            targetRef: TargetReference(rawValue: "trk_peer")
        )
        let oneOutputPerSource = graph(
            nodes: [trackNode, peer, busNode(1), busNode(2)],
            edges: [first, assignment(.mainOutput, source: peer.id, destination: "bus-2")]
        )
        #expect(oneOutputPerSource.isConsistent)

        let noOutput = RoutingNode(
            id: "track-no-output",
            kind: .track,
            displayName: "No Output",
            busNumber: nil,
            targetRef: TargetReference(rawValue: "trk_no_output"),
            outputClassification: .noOutput
        )
        let explicitNoOutput = graph(
            nodes: [trackNode, noOutput, busNode(1), busNode(2)],
            edges: [first]
        )
        #expect(explicitNoOutput.isConsistent, "No Output is valid without an invented main-output edge")

        let invalid = graph(
            nodes: [trackNode, busNode(1), busNode(2)],
            edges: [first, competing]
        )
        #expect(!invalid.isConsistent)
        let refused = evaluate(request(), against: invalid)
        #expect(!refused.allowed)
        #expect(refused.rejections.contains(
            .partialGraphUnsafe(reason: "routing graph is incomplete or inconsistent")
        ))
        #expect(!refused.writeAttempted)
    }

    @Test(arguments: [false, true])
    func inputDiffPairsTheSameReceiverWhenItsBusChanges(reversed: Bool) {
        let old = assignment(.inputAssignment, source: "bus-1", destination: "receiver-a")
        let new = assignment(.inputAssignment, source: "bus-2", destination: "receiver-a")
        let peer = assignment(.inputAssignment, source: "bus-1", destination: "receiver-b")
        let before = inputReceiverGraph(reversed ? [peer, old] : [old, peer])
        let after = inputReceiverGraph(reversed ? [peer, new] : [new, peer])
        let diff = routingDiff(before: before, after: after)
        #expect(diff.inputChanges == [.init(before: old, after: new)])
        #expect(diff.addedSends.isEmpty && diff.removedSends.isEmpty && diff.changedSends.isEmpty)
    }

    @Test(arguments: [false, true])
    func inputDiffPreservesTwoReceiversExchangingBuses(reversed: Bool) {
        let oldA = assignment(.inputAssignment, source: "bus-1", destination: "receiver-a")
        let oldB = assignment(.inputAssignment, source: "bus-2", destination: "receiver-b")
        let newA = assignment(.inputAssignment, source: "bus-2", destination: "receiver-a")
        let newB = assignment(.inputAssignment, source: "bus-1", destination: "receiver-b")
        let diff = routingDiff(before: inputReceiverGraph(reversed ? [oldB, oldA] : [oldA, oldB]),
            after: inputReceiverGraph(reversed ? [newB, newA] : [newA, newB]))
        #expect(diff.inputChanges == [.init(before: oldA, after: newA), .init(before: oldB, after: newB)])
    }

    @Test func graphDiffDetectsInputAndOutputChanges() {
        let input = RoutingNode(id: "input-1", kind: .input, displayName: "Input 1", busNumber: nil, targetRef: nil)
        let outputA = RoutingNode(id: "output-1", kind: .output, displayName: "Stereo Out", busNumber: nil, targetRef: nil)
        let outputB = RoutingNode(id: "output-2", kind: .output, displayName: "Output 3-4", busNumber: nil, targetRef: nil)
        let beforeInput = assignment(.inputAssignment, source: "track-1", destination: "input-1")
        let beforeOutput = assignment(.mainOutput, source: "track-1", destination: "output-1")
        let afterOutput = assignment(.mainOutput, source: "track-1", destination: "output-2")
        let before = graph(nodes: [trackNode, input, outputA], edges: [beforeInput, beforeOutput])
        let after = graph(nodes: [trackNode, outputB], edges: [afterOutput])

        let diff = routingDiff(before: before, after: after)

        #expect(diff.inputChanges == [RoutingEdgeChange(before: beforeInput, after: nil)])
        #expect(diff.outputChanges == [RoutingEdgeChange(before: beforeOutput, after: afterOutput)])
    }

    /// Kills: removing the coverage clause from `isConsistent` — a graph that claims `complete`
    /// with any one domain partial, unread, moved or not observed would then pass the gate. The
    /// all-complete control in the same run is what shows the refusal is about the coverage.
    @Test func completeWithANonCompleteDomainIsInconsistentAndTheGateRejects() {
        let control = graph()
        #expect(control.isConsistent)
        #expect(evaluate(request(replaceExisting: true), against: control).allowed)

        let others: [RoutingCoverageState] = [.partial, .unavailable, .unstable, .notObserved]
        for state in others {
            let domain = RoutingDomainCoverage(state: state, reasons: ["not read"])
            for (name, coverage) in allComplete.eachDomainReplaced(by: domain) {
                let claimed = graph(complete: true, partialReason: nil, coverage: coverage)
                let decision = evaluate(request(replaceExisting: true), against: claimed)

                #expect(!claimed.isConsistent, "\(name) \(state.rawValue)")
                #expect(!decision.allowed, "\(name) \(state.rawValue)")
                #expect(decision.rejections.contains(
                    .partialGraphUnsafe(reason: "routing graph is incomplete or inconsistent")
                ), "\(name) \(state.rawValue)")
                #expect(!decision.writeAttempted)
            }
        }
    }

    /// Kills: dropping the edge-domain clause from `isConsistent` — a partial graph carrying a
    /// send edge while `sends` was never observed would read as consistent.
    @Test func anEdgeFromADomainThatWasNotReadIsInconsistent() {
        let edges = [sendEdge(send(slot: 0, bus: 1, level: 0.5), destination: "bus-1")]
        let readSends = graph(complete: false, partialReason: "partial", edges: edges)
        let unreadSends = graph(
            complete: false,
            partialReason: "partial",
            edges: edges,
            coverage: allComplete.with(
                population: partialDomain,
                sends: RoutingDomainCoverage(state: .notObserved, reasons: ["not observed"])
            )
        )

        #expect(readSends.isConsistent)
        #expect(!unreadSends.isConsistent)
    }

    @Test func routingGraphCodableRoundTrip() throws {
        let original = graph()
        let decoded = try JSONDecoder().decode(
            RoutingGraph.self,
            from: JSONEncoder().encode(original)
        )

        #expect(decoded == original)
    }

    private let projectRef = TargetReference(rawValue: "prj_test")
    private let sourceRef = TargetReference(rawValue: "trk_source")

    private var trackNode: RoutingNode {
        RoutingNode(id: "track-1", kind: .track, displayName: "Vocal", busNumber: nil, targetRef: sourceRef)
    }

    private func destinationRef(_ bus: Int) -> TargetReference {
        TargetReference(rawValue: "mix_bus_\(bus)")
    }

    private func busNode(_ bus: Int) -> RoutingNode {
        RoutingNode(
            id: "bus-\(bus)",
            kind: .bus,
            displayName: "Bus \(bus)",
            busNumber: bus,
            targetRef: destinationRef(bus)
        )
    }

    private func send(slot: Int, bus: Int, level: Double?) -> SendEdge {
        SendEdge(
            sourceTrackRef: sourceRef,
            physicalSlot: slot,
            destinationBusNumber: bus,
            destinationRef: destinationRef(bus),
            displayedName: "Bus \(bus)",
            level: level,
            mode: "post-fader",
            enabled: true
        )
    }

    private func sendEdge(_ send: SendEdge, destination: String) -> RoutingEdge {
        RoutingEdge(
            kind: .send,
            source: "track-1",
            destination: destination,
            send: send,
            provenance: .axMixerStrip
        )
    }

    private func assignment(
        _ kind: RoutingEdgeKind,
        source: String,
        destination: String
    ) -> RoutingEdge {
        RoutingEdge(
            kind: kind,
            source: source,
            destination: destination,
            send: nil,
            provenance: .axMixerStrip
        )
    }

    /// Coverage defaults to what `complete` claims: every domain complete, or population partial.
    private func graph(
        complete: Bool = true,
        partialReason: String? = nil,
        nodes: [RoutingNode]? = nil,
        edges: [RoutingEdge]? = nil,
        coverage: RoutingCoverage? = nil
    ) -> RoutingGraph {
        RoutingGraph(
            projectReference: projectRef,
            projectEpoch: 7,
            complete: complete,
            partialReason: partialReason,
            nodes: nodes ?? [trackNode, busNode(1)],
            edges: edges ?? [sendEdge(send(slot: 0, bus: 1, level: 0.5), destination: "bus-1")],
            provenance: [.axMixerStrip],
            snapshotId: "snap_7_t1_m1_p1",
            coverage: coverage ?? (complete ? allComplete : allComplete.with(population: partialDomain))
        )
    }

    private let partialDomain = RoutingDomainCoverage(state: .partial, reasons: ["mixer filters unread"])

    private var allComplete: RoutingCoverage {
        .uniform(RoutingDomainCoverage(state: .complete, reasons: []))
    }

    private func request(
        physicalSlot: Int = 0,
        destinationBusNumber: Int? = 1,
        destinationRef: TargetReference? = TargetReference(rawValue: "mix_bus_1"),
        replaceExisting: Bool = false,
        expectedProjectEpoch: UInt64 = 7
    ) -> RoutingWriteRequest {
        RoutingWriteRequest(
            sourceTrackRef: sourceRef,
            physicalSlot: physicalSlot,
            destinationBusNumber: destinationBusNumber,
            destinationRef: destinationRef,
            replaceExisting: replaceExisting,
            expectedProjectEpoch: expectedProjectEpoch
        )
    }
}

private extension RoutingCoverage {
    func with(
        population: RoutingDomainCoverage? = nil,
        sends: RoutingDomainCoverage? = nil
    ) -> RoutingCoverage {
        RoutingCoverage(
            population: population ?? self.population,
            stripTrackAssociation: stripTrackAssociation,
            mainOutput: mainOutput,
            physicalOutput: physicalOutput,
            busToAuxInput: busToAuxInput,
            sends: sends ?? self.sends
        )
    }

    func eachDomainReplaced(by domain: RoutingDomainCoverage) -> [(String, RoutingCoverage)] {
        [
            ("population", RoutingCoverage(population: domain, stripTrackAssociation: stripTrackAssociation,
                                           mainOutput: mainOutput, physicalOutput: physicalOutput,
                                           busToAuxInput: busToAuxInput, sends: sends)),
            ("strip_track_association", RoutingCoverage(population: population, stripTrackAssociation: domain,
                                                        mainOutput: mainOutput, physicalOutput: physicalOutput,
                                                        busToAuxInput: busToAuxInput, sends: sends)),
            ("main_output", RoutingCoverage(population: population, stripTrackAssociation: stripTrackAssociation,
                                            mainOutput: domain, physicalOutput: physicalOutput,
                                            busToAuxInput: busToAuxInput, sends: sends)),
            ("physical_output", RoutingCoverage(population: population, stripTrackAssociation: stripTrackAssociation,
                                                mainOutput: mainOutput, physicalOutput: domain,
                                                busToAuxInput: busToAuxInput, sends: sends)),
            ("bus_to_aux_input", RoutingCoverage(population: population, stripTrackAssociation: stripTrackAssociation,
                                                 mainOutput: mainOutput, physicalOutput: physicalOutput,
                                                 busToAuxInput: domain, sends: sends)),
            ("sends", RoutingCoverage(population: population, stripTrackAssociation: stripTrackAssociation,
                                      mainOutput: mainOutput, physicalOutput: physicalOutput,
                                      busToAuxInput: busToAuxInput, sends: domain)),
        ]
    }
}
