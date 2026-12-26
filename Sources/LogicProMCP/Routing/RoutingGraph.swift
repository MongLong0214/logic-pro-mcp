import Foundation

let routingPhysicalSendSlots = 0..<12

enum RoutingNodeKind: String, Codable, Sendable {
    case track
    /// An independently observed Mixer strip; its Arrange association remains unknown.
    case physicalStrip = "physical_strip"
    case aux
    case bus
    case input
    case output
}

/// What a source strip's output-slot description was classified as (#291).
///
/// A classification of the SOURCE's own slot, read by the canon-derived label sets in
/// `AXLocalePolicy`. Classification alone gives `physicalOutput` and `noOutput` no node or edge;
/// the legacy `bus` projection publishes `bus_<n>`. Separate request-held checked menu evidence
/// can publish output endpoints without trusting these display labels. `unclassified` is a label none of the sets
/// recognise — an I/O-label rename, or a locale the sets do not carry — and is never guessed into
/// one of the other three.
enum RoutingOutputClassification: String, Codable, Sendable {
    case physicalOutput = "physical_output"
    case bus
    case noOutput = "no_output"
    case unclassified
}

struct RoutingNode: Codable, Equatable, Sendable {
    let id: String
    let kind: RoutingNodeKind
    let displayName: String
    let busNumber: Int?
    let targetRef: TargetReference?
    /// What the source strip displays in its output slot. This is a label, not
    /// an identity: it is locale- and user-rename-dependent, and may repeat.
    let observedOutputLabel: String?
    /// How `observedOutputLabel` classified. Nil when the slot was not read, and on every node
    /// that is not a source.
    let outputClassification: RoutingOutputClassification?
    /// Captured own input-control display evidence, not a bus/port identity or an edge.
    let observedInputSlot: InputSlotObservation?
    /// Historical fixed-label observation, independently bound to this physical owner.
    let observedTypeLabel: StripTypeLabelObservation?

    enum CodingKeys: String, CodingKey {
        case id, kind, displayName, busNumber, targetRef
        case observedOutputLabel = "observed_output_label"
        case outputClassification = "output_classification"
        case observedInputSlot = "observed_input_slot"
        case observedTypeLabel = "observed_type_label"
    }

    init(
        id: String,
        kind: RoutingNodeKind,
        displayName: String,
        busNumber: Int?,
        targetRef: TargetReference?,
        observedOutputLabel: String? = nil,
        outputClassification: RoutingOutputClassification? = nil,
        observedInputSlot: InputSlotObservation? = nil,
        observedTypeLabel: StripTypeLabelObservation? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.busNumber = busNumber
        self.targetRef = targetRef
        self.observedOutputLabel = observedOutputLabel
        self.outputClassification = outputClassification
        self.observedInputSlot = observedInputSlot
        self.observedTypeLabel = observedTypeLabel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(RoutingNodeKind.self, forKey: .kind)
        displayName = try container.decode(String.self, forKey: .displayName)
        busNumber = try container.decodeIfPresent(Int.self, forKey: .busNumber)
        targetRef = try container.decodeIfPresent(TargetReference.self, forKey: .targetRef)
        observedOutputLabel = try container.decodeIfPresent(String.self, forKey: .observedOutputLabel)
        outputClassification = try container.decodeIfPresent(
            RoutingOutputClassification.self,
            forKey: .outputClassification
        )
        observedInputSlot = try container.decodeIfPresent(InputSlotObservation.self, forKey: .observedInputSlot)
        observedTypeLabel = try container.decodeIfPresent(StripTypeLabelObservation.self, forKey: .observedTypeLabel)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(displayName, forKey: .displayName)
        try container.encodeIfPresent(busNumber, forKey: .busNumber)
        try container.encodeIfPresent(targetRef, forKey: .targetRef)
        try container.encodeIfPresent(observedOutputLabel, forKey: .observedOutputLabel)
        try container.encodeIfPresent(outputClassification, forKey: .outputClassification)
        try container.encodeIfPresent(observedInputSlot, forKey: .observedInputSlot)
        try container.encodeIfPresent(observedTypeLabel, forKey: .observedTypeLabel)
    }
}

enum RoutingEdgeKind: String, Codable, Sendable {
    case inputAssignment
    case mainOutput
    case send
}

struct SendEdge: Codable, Equatable, Sendable {
    let sourceTrackRef: TargetReference
    let physicalSlot: Int
    let destinationBusNumber: Int?
    let destinationRef: TargetReference?
    let displayedName: String
    let level: Double?
    let mode: String?
    let enabled: Bool
}

enum RoutingProvenance: String, Codable, Sendable {
    case axMixerStrip
    case axOutputMenuCheckmark
    case axSendMenuCheckmark
    case axInputMenuCheckmark
    case mcuEcho
    case other
}

struct RoutingEdge: Codable, Equatable, Sendable {
    let kind: RoutingEdgeKind
    let source: String
    let destination: String
    let send: SendEdge?
    let provenance: RoutingProvenance
    /// Read-only source census identity. This does not establish SendEdge.physicalSlot.
    var observedSendOrdinal: Int? = nil

    // AX identity lives only within the observing process. Decoded graphs have
    // no custody and cannot silently correlate parallel sends by row number.
    struct SendWitness: Equatable, Sendable {
        let control: AXLogicProElements.AssignedSendMenuControl
        static func == (lhs: Self, rhs: Self) -> Bool {
            let held = rhs.control
            return lhs.control.matches(.init(ordinal: lhs.control.ordinal, group: held.group, list: held.list,
                bypass: held.bypass, sourcePath: held.sourcePath, parentProxy: held.parentProxy, level: held.level))
        }
    }
    var sendWitness: SendWitness? = nil
    private enum CodingKeys: String, CodingKey {
        case kind, source, destination, send, provenance, observedSendOrdinal
    }
}

enum RoutingCoverageState: String, Codable, Sendable {
    case complete
    case partial
    case unavailable
    case unstable
    case notObserved = "not_observed"
}

/// One routing domain's coverage and the reasons it is not `complete`.
struct RoutingDomainCoverage: Codable, Equatable, Sendable {
    let state: RoutingCoverageState
    let reasons: [String]
}

/// Per-domain coverage of a routing graph (#291).
///
/// The graph is `complete` only when every domain is; `isConsistent` enforces that, so a graph
/// that claims completeness while any domain is partial, unread, moved or not observed is refused
/// by `RoutingWriteGate` without that gate knowing the domains exist.
struct RoutingCoverage: Codable, Equatable, Sendable {
    let population: RoutingDomainCoverage
    let stripTrackAssociation: RoutingDomainCoverage
    let mainOutput: RoutingDomainCoverage
    let physicalOutput: RoutingDomainCoverage
    let busToAuxInput: RoutingDomainCoverage
    let sends: RoutingDomainCoverage

    enum CodingKeys: String, CodingKey {
        case population
        case stripTrackAssociation = "strip_track_association"
        case mainOutput = "main_output"
        case physicalOutput = "physical_output"
        case busToAuxInput = "bus_to_aux_input"
        case sends
    }

    /// Every domain the same, for a capture that answers nothing domain by domain.
    static func uniform(_ domain: RoutingDomainCoverage) -> RoutingCoverage {
        RoutingCoverage(
            population: domain,
            stripTrackAssociation: domain,
            mainOutput: domain,
            physicalOutput: domain,
            busToAuxInput: domain,
            sends: domain
        )
    }

    /// In wire order.
    var domains: [RoutingDomainCoverage] {
        [population, stripTrackAssociation, mainOutput, physicalOutput, busToAuxInput, sends]
    }

    var isComplete: Bool {
        domains.allSatisfy { $0.state == .complete }
    }

    /// The domain whose evidence an edge of `kind` rests on. The legacy `bus_to_aux_input`
    /// wire key also covers checked bus/physical inputs to a request-held physical receiver.
    func domain(for kind: RoutingEdgeKind) -> RoutingDomainCoverage {
        switch kind {
        case .mainOutput: return mainOutput
        case .send: return sends
        case .inputAssignment: return busToAuxInput
        }
    }
}

struct RoutingGraph: Codable, Equatable, Sendable {
    /// Issued through `ProjectReferenceIssuance`, the same observed project
    /// identity `logic://project/info` uses, from the cached name and bundle
    /// path only. Nil, with the reason in `partialReason`, when the cache does
    /// not yet carry both.
    let projectReference: TargetReference?
    let projectEpoch: UInt64
    let complete: Bool
    let partialReason: String?
    let nodes: [RoutingNode]
    let edges: [RoutingEdge]
    let provenance: [RoutingProvenance]
    /// The opaque identity of the capture, `SessionPopulationObservation.snapshotID(for:)`
    /// of the same capture, so it equals `inspect_session`'s `snapshot_id` for that capture.
    let snapshotId: String
    let coverage: RoutingCoverage

    enum CodingKeys: String, CodingKey {
        case projectReference, projectEpoch, complete, partialReason, nodes, edges, provenance
        case snapshotId = "snapshot_id"
        case coverage
    }

    // Paths follow node IDs. Splitting a referenced receiver's input and
    // output across two IDs can conceal a return to the proposed source.
    fileprivate var supportsPathChecks: Bool {
        guard complete, isConsistent else { return false }
        let references = nodes.compactMap(\.targetRef)
        return Set(references).count == references.count
    }

    // Unknown continuation can hide a path, but cannot erase a path already witnessed.
    fileprivate var unresolvedReturns: Set<String> {
        let buses = Set(nodes.filter { $0.kind == .bus }.map(\.id))
        let receivers = Set(edges.filter { $0.kind == .inputAssignment && buses.contains($0.source) }
            .map(\.destination))
        let outputs = Dictionary(uniqueKeysWithValues: edges.filter { $0.kind == .mainOutput }
            .map { ($0.source, $0.destination) })
        return Set(nodes.compactMap { node in
            guard receivers.contains(node.id) else { return nil }
            if let destination = outputs[node.id] {
                return node.outputClassification == .bus && !buses.contains(destination) ? node.id : nil
            }
            switch node.outputClassification {
            case .noOutput, .physicalOutput: return nil
            case .bus, .unclassified, nil: return node.id
            }
        })
    }

    var isConsistent: Bool {
        // Completeness is the coverage's to claim, and an edge is published only from a domain
        // that was read.
        guard complete == coverage.isComplete,
              edges.allSatisfy({ [.complete, .partial].contains(coverage.domain(for: $0.kind).state) })
        else {
            return false
        }
        if !complete {
            return partialReason?.isEmpty == false
        }
        guard partialReason == nil, edges.allSatisfy({ $0.observedSendOrdinal == nil }) else { return false }
        // Reachability follows node IDs. Splitting one logical bus across IDs can
        // hide its return path, even if a send names a unique destination ref.
        // Several receivers may still take input from the same bus node.
        var busNumbers = Set<Int>()
        for node in nodes where node.kind == .bus {
            guard let number = node.busNumber, OutputAssignment.busNumbers.contains(number),
                  busNumbers.insert(number).inserted else { return false }
        }

        let nodeIDs = Set(nodes.map(\.id))
        guard nodeIDs.count == nodes.count,
              edges.allSatisfy({ nodeIDs.contains($0.source) && nodeIDs.contains($0.destination) }),
              edges.allSatisfy({ provenance.contains($0.provenance) })
        else {
            return false
        }

        var occupiedSlots = Set<SendSlot>()
        var inputReceivers = Set<String>()
        var mainOutputSources = Set<String>()
        for edge in edges {
            if edge.kind != .send {
                guard edge.send == nil else { return false }
                if edge.kind == .inputAssignment,
                   !inputReceivers.insert(edge.destination).inserted { return false }
                if edge.kind == .mainOutput,
                   !mainOutputSources.insert(edge.source).inserted { return false }
                continue
            }
            guard let send = edge.send,
                  routingPhysicalSendSlots.contains(send.physicalSlot),
                  nodes.first(where: { $0.id == edge.source })?.targetRef == send.sourceTrackRef,
                  let destination = nodes.first(where: { $0.id == edge.destination }),
                  destination.matchesSendDestination(number: send.destinationBusNumber, reference: send.destinationRef),
                  occupiedSlots.insert(
                    SendSlot(source: send.sourceTrackRef, physicalSlot: send.physicalSlot)
                  ).inserted
            else {
                return false
            }
        }
        return true
    }
}

private struct SendSlot: Hashable {
    let source: TargetReference
    let physicalSlot: Int
}

extension RoutingNode {
    /// A send enters the logical bus before it reaches any receiver. Starting
    /// reachability at one aux would skip the other returns on that bus.
    func matchesSendDestination(number: Int?, reference: TargetReference?) -> Bool {
        guard kind == .bus, number != nil || reference != nil else { return false }
        if let number, busNumber != number { return false }
        if let reference, targetRef != reference { return false }
        return true
    }
}

enum RoutingPathState: String, Sendable {
    case connected
    case disconnected
    case unverified
}

/// A structural path through the recorded directed edges, not audible signal, channel-format
/// compatibility or sidechain/monitor safety. Complete endpoint/edge evidence is mandatory;
/// bypass and level never delete an observed send connection. Callers bind the graph to their
/// capture before using this shared #291 predicate. No scanner or planner policy lives here.
func routingPath(from sourceRef: TargetReference, to sinkNodeID: String, in graph: RoutingGraph) -> RoutingPathState {
    guard graph.supportsPathChecks else { return .unverified }
    let sources = graph.nodes.filter { $0.targetRef == sourceRef }
    let sinks = graph.nodes.filter { $0.id == sinkNodeID }
    guard sources.count == 1, let source = sources.first,
          sinks.count == 1, let sink = sinks.first, [.bus, .aux, .output].contains(sink.kind),
          source.id != sinkNodeID else { return .unverified }
    let outputs = graph.edges.filter { $0.kind == .mainOutput }
    guard Dictionary(grouping: outputs, by: \.source).values.allSatisfy({ $0.count == 1 }) else {
        return .unverified
    }
    // Legacy display classification does not establish complete-path output identity.
    // New request-held output endpoint edges retain partial coverage and do not bypass this guard.
    // Parallel sends still participate when the complete graph is otherwise supported.
    let outputSources = Set(outputs.map(\.source))
    guard graph.nodes.allSatisfy({
        ($0.outputClassification != .noOutput && $0.outputClassification != .physicalOutput)
            || !outputSources.contains($0.id)
    }) else {
        return .unverified
    }
    return routingReachability(from: source.id, to: sinkNodeID,
        adjacency: Dictionary(grouping: graph.edges, by: \.source), unresolved: graph.unresolvedReturns)
}

/// Whether newly connected endpoints introduce a directed cycle in the recorded graph.
/// Existing cycles and scalar-only send changes are not new connections. This is structural
/// evidence only, not audio safety or permission to repair an intentional existing path.
/// The caller owns capture binding and execution-time observation; absent evidence stays unknown.
func routingIntroducesCycle(before: RoutingGraph, after: RoutingGraph) -> Bool? {
    guard before.supportsPathChecks, after.supportsPathChecks,
          before.projectReference == after.projectReference,
          before.projectEpoch == after.projectEpoch, before.snapshotId == after.snapshotId else { return nil }
    let previous = Dictionary(grouping: before.edges, by: \.source)
    let adjacency = Dictionary(grouping: after.edges, by: \.source)
    let unresolved = after.unresolvedReturns
    var uncertain = false
    for edge in after.edges {
        guard !(previous[edge.source] ?? []).contains(where: { $0.destination == edge.destination }) else { continue }
        switch routingReachability(from: edge.destination, to: edge.source, adjacency: adjacency, unresolved: unresolved) {
        case .connected: return true
        case .unverified: uncertain = true
        case .disconnected: break
        }
    }
    return uncertain ? nil : false
}

/// Test one proposed endpoint connection without inventing send scalar metadata.
/// An already recorded arc is not a new structural cycle. Capture binding and native
/// execution safety remain the caller's responsibility, as with routingIntroducesCycle.
func routingConnectionIntroducesCycle(from source: String, to destination: String,
                                      in graph: RoutingGraph) -> Bool? {
    guard graph.supportsPathChecks,
          graph.nodes.filter({ $0.id == source }).count == 1,
          graph.nodes.filter({ $0.id == destination }).count == 1 else { return nil }
    let adjacency = Dictionary(grouping: graph.edges, by: \.source)
    if (adjacency[source] ?? []).contains(where: { $0.destination == destination }) { return false }
    switch routingReachability(from: destination, to: source, adjacency: adjacency, unresolved: graph.unresolvedReturns) {
    case .connected: return true
    case .unverified: return nil
    case .disconnected: return false
    }
}

private func routingReachability(from source: String, to destination: String,
                                  adjacency: [String: [RoutingEdge]], unresolved: Set<String>) -> RoutingPathState {
    var pending = [source]
    var visited = Set<String>()
    while let node = pending.popLast() {
        guard visited.insert(node).inserted else { continue }
        if node == destination { return .connected }
        pending.append(contentsOf: (adjacency[node] ?? []).map(\.destination))
    }
    return visited.isDisjoint(with: unresolved) ? .disconnected : .unverified
}
