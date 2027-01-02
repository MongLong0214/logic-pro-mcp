import Foundation

struct TargetReference: Codable, Hashable, Sendable {
    let rawValue: String
}

enum TargetKind: String, Codable, Sendable {
    case project
    case track
    case mixerStrip
    case pluginInsert

    fileprivate var referencePrefix: String {
        switch self {
        case .project: "prj"
        case .track: "trk"
        case .mixerStrip: "mix"
        case .pluginInsert: "ins"
        }
    }
}

struct TargetDescriptor: Hashable, Sendable {
    let trackIndex: Int
    let trackName: String
    let projectName: String?
    let projectFilePath: String?
    let projectEpoch: UInt64?

    init(
        trackIndex: Int,
        trackName: String,
        projectName: String? = nil,
        projectFilePath: String? = nil,
        projectEpoch: UInt64? = nil
    ) {
        self.trackIndex = trackIndex
        self.trackName = trackName
        self.projectName = projectName
        self.projectFilePath = projectFilePath
        self.projectEpoch = projectEpoch
    }

    static func project(name: String, filePath: String, epoch: UInt64) -> TargetDescriptor {
        TargetDescriptor(
            trackIndex: -1,
            trackName: "",
            projectName: name,
            projectFilePath: filePath,
            projectEpoch: epoch
        )
    }

    var fingerprint: String {
        if let projectName, let projectFilePath, let projectEpoch {
            return "project:name=\(projectName.utf8.count):\(projectName)|path=\(projectFilePath.utf8.count):\(projectFilePath)|epoch=\(projectEpoch)"
        }
        return "\(trackIndex):\(trackName.utf8.count):\(trackName)"
    }

    static func pluginInsertIndex(from fingerprint: String) -> Int? {
        let bytes = Array(fingerprint.utf8)
        guard let firstSeparator = bytes.firstIndex(of: 58),
              let secondSeparator = bytes[(firstSeparator + 1)...].firstIndex(of: 58),
              firstSeparator > 0,
              secondSeparator > firstSeparator + 1,
              let nameLength = Int(String(decoding: bytes[(firstSeparator + 1)..<secondSeparator], as: UTF8.self))
        else {
            return nil
        }
        let nameStart = secondSeparator + 1
        guard nameStart <= bytes.count,
              nameLength >= 0,
              nameLength <= bytes.count - nameStart
        else {
            return nil
        }
        let suffixStart = nameStart + nameLength
        let marker = Array("|insert=".utf8)
        guard suffixStart <= bytes.count,
              bytes[suffixStart...].starts(with: marker)
        else {
            return nil
        }
        let tokenStart = suffixStart + marker.count
        let tokenEnd = bytes[tokenStart...].firstIndex(of: 124) ?? bytes.count
        guard tokenStart < tokenEnd else { return nil }
        return Int(String(decoding: bytes[tokenStart..<tokenEnd], as: UTF8.self))
    }

    var isProjectIdentity: Bool {
        projectName != nil && projectFilePath != nil && projectEpoch != nil
    }
}

struct TargetBinding: Sendable {
    let reference: TargetReference
    let kind: TargetKind
    let serverSessionID: UUID
    let projectEpoch: UInt64
    let topologyGeneration: UInt64
    let descriptor: TargetDescriptor
    let observedFingerprint: String
    let pluginInsertIndex: Int?
    var physicalTrack: AXTrackBinding.Binding? = nil
    var physicalMixerStrip: AXMixerStripBinding.Binding? = nil
    let createdAt: ContinuousClock.Instant
}

struct TargetRegistrySnapshot: Equatable, Sendable {
    let projectEpoch: UInt64
    let topologyGeneration: UInt64
    var allowsReferences = true
}

actor TargetRegistry {
    private let serverSessionID: UUID
    private var projectEpoch: UInt64 = 0
    private var topologyGeneration: UInt64 = 0
    private var bindings: [TargetReference: TargetBinding] = [:]
    private var currentProjectDescriptor: TargetDescriptor?
    // Comparison only. A topology change still revokes all binding authority.
    private var descriptorBeforeTopologyChange: TargetDescriptor?
    private var polledDocument: AccessibilityChannel.RailDocument?
    private var epochReason = "initial"
    /// Outlives the bindings, so that an expired reference can be told from one that was never given out (#2080).
    private var issued = Set<TargetReference>()
    func hasIssued(_ reference: TargetReference) -> Bool { issued.contains(reference) }
    var projectLifetime: (epoch: UInt64, reason: String) { (projectEpoch, epochReason) }

    /// Only a committed rail observation can change this owner. A title edit
    /// within the same window is not a new project lifetime.
    func acceptRail(_ document: AccessibilityChannel.RailDocument, ifCurrent snapshot: TargetRegistrySnapshot) {
        guard currentSnapshot == snapshot else { return }
        if let previous = polledDocument {
            if !previous.sameWindow(as: document) {
                #if FAULT_TEST_SEAM
                let transition = "rail_window_\(CFHash(previous.window))_to_\(CFHash(document.window))"
                OperationTraceContext.traceMenuProbe(transition + "_same_path_\(previous.path == document.path)")
                #endif
                bumpProjectEpoch(reason: "rail_window_changed")
            } else if previous.path != document.path {
                bumpProjectEpoch(reason: "rail_path_changed")
            }
        } else if let path = (currentProjectDescriptor ?? descriptorBeforeTopologyChange)?.projectFilePath,
                  path != document.path {
            bumpProjectEpoch(reason: "rail_path_changed")
        }
        polledDocument = document
        descriptorBeforeTopologyChange = nil
        currentProjectDescriptor = ProjectReferenceIssuance.descriptor(
            name: document.name, filePath: document.path, epoch: projectEpoch)
    }

    func observedClosure() {
        if polledDocument != nil || currentProjectDescriptor != nil || descriptorBeforeTopologyChange != nil || !bindings.isEmpty {
            bumpProjectEpoch(reason: "observed_closure")
        }
    }

    init(serverSessionID: UUID = UUID()) {
        self.serverSessionID = serverSessionID
    }

    var currentProjectEpoch: UInt64 { projectEpoch }
    var currentTopologyGeneration: UInt64 { topologyGeneration }
    var currentProjectIdentity: TargetDescriptor? { currentProjectDescriptor }
    var currentSnapshot: TargetRegistrySnapshot {
        TargetRegistrySnapshot(
            projectEpoch: projectEpoch,
            topologyGeneration: topologyGeneration,
            allowsReferences: polledDocument == nil || polledDocument?.path != nil
        )
    }

    /// A request-owned native project observation cannot inherit another document's bindings.
    /// Reuse the existing project descriptor and epoch, invalidating in-flight old snapshots too.
    func snapshotForObservedProject(
        _ project: ProjectInfo, ifCurrent snapshot: TargetRegistrySnapshot,
        stoppingWhen stop: @Sendable () -> Bool
    ) -> TargetRegistrySnapshot? {
        guard !stop(), currentSnapshot.allowsReferences, snapshot.projectEpoch == projectEpoch,
              snapshot.topologyGeneration == topologyGeneration else { return nil }
        let observed = ProjectReferenceIssuance.descriptor(
            name: project.name, filePath: project.filePath, epoch: projectEpoch
        )
        let previous = currentProjectDescriptor ?? descriptorBeforeTopologyChange
        if observed == nil || observed != previous {
            bumpProjectEpoch(reason: observed == nil ? "project_unidentified" :
                (previous == nil ? "project_first_observed" : "project_descriptor_changed"))
            currentProjectDescriptor = ProjectReferenceIssuance.descriptor(
                name: project.name, filePath: project.filePath, epoch: projectEpoch
            )
        } else {
            currentProjectDescriptor = observed
            descriptorBeforeTopologyChange = nil
        }
        return currentSnapshot
    }

    func bind(
        kind: TargetKind,
        descriptor: TargetDescriptor,
        fingerprint: String,
        pluginInsertIndex: Int? = nil,
        physicalTrack: AXTrackBinding.Binding? = nil,
        physicalMixerStrip: AXMixerStripBinding.Binding? = nil
    ) -> TargetReference {
        if kind == .project, currentProjectDescriptor != descriptor {
            descriptorBeforeTopologyChange = nil
            currentProjectDescriptor = descriptor
            bindings = bindings.filter { $0.value.kind != .project }
        }
        if kind == .track, let physicalTrack {
            // A fresh population can observe a recycled header before anyone
            // resolves its old reference. Retire every contradicted old alias,
            // even when a matching newer alias is found first below.
            for binding in bindings.values where binding.kind == .track
                && binding.serverSessionID == serverSessionID && binding.projectEpoch == projectEpoch
                && binding.topologyGeneration == topologyGeneration {
                binding.physicalTrack?.observeNewerBinding(physicalTrack)
            }
        }
        if let binding = bindings.values.first(where: { binding in
            if let physicalTrack {
                return kind == .track && binding.kind == .track
                    && binding.serverSessionID == serverSessionID && binding.projectEpoch == projectEpoch
                    && binding.topologyGeneration == topologyGeneration
                    && binding.physicalTrack?.matches(physicalTrack) == true
                    && binding.descriptor.trackIndex == descriptor.trackIndex
                    && binding.observedFingerprint.utf8.elementsEqual(fingerprint.utf8)
                    && binding.descriptor.trackName.utf8.elementsEqual(descriptor.trackName.utf8)
            }
            if let physicalMixerStrip {
                return binding.kind == kind
                    && binding.serverSessionID == serverSessionID
                    && binding.projectEpoch == projectEpoch
                    && binding.topologyGeneration == topologyGeneration
                    && binding.physicalMixerStrip?.matches(physicalMixerStrip) == true
                    // A fresh read after a rename must issue the new name, even
                    // when Logic kept the physical strip. Reordering alone is fine.
                    && binding.descriptor.trackName.utf8.elementsEqual(descriptor.trackName.utf8)
            }
            return
            binding.physicalTrack == nil && binding.physicalMixerStrip == nil && binding.kind == kind
                && binding.serverSessionID == serverSessionID
                && binding.projectEpoch == projectEpoch
                && binding.topologyGeneration == topologyGeneration
                && binding.descriptor == descriptor
                && (kind == .project || binding.descriptor.trackName.utf8.elementsEqual(descriptor.trackName.utf8))
                && (kind == .project ? binding.observedFingerprint == fingerprint
                    : binding.observedFingerprint.utf8.elementsEqual(fingerprint.utf8))
        }) {
            return binding.reference
        }

        let reference = TargetReference(
            rawValue: "\(kind.referencePrefix)_\(UUID().uuidString)"
        )
        bindings[reference] = TargetBinding(
            reference: reference,
            kind: kind,
            serverSessionID: serverSessionID,
            projectEpoch: projectEpoch,
            topologyGeneration: topologyGeneration,
            descriptor: descriptor,
            observedFingerprint: fingerprint,
            pluginInsertIndex: kind == .pluginInsert
                ? pluginInsertIndex ?? TargetDescriptor.pluginInsertIndex(from: fingerprint)
                : nil,
            physicalTrack: physicalTrack,
            physicalMixerStrip: physicalMixerStrip,
            createdAt: ContinuousClock().now
        )
        issued.insert(reference)
        return reference
    }

    func bind(
        kind: TargetKind,
        descriptor: TargetDescriptor,
        fingerprint: String,
        snapshot: TargetRegistrySnapshot,
        physicalTrack: AXTrackBinding.Binding? = nil,
        physicalMixerStrip: AXMixerStripBinding.Binding? = nil,
        stoppingWhen stop: @Sendable () -> Bool = { false }
    ) -> TargetReference? {
        guard !Task.isCancelled, !stop(), snapshot.projectEpoch == projectEpoch,
              snapshot.topologyGeneration == topologyGeneration else {
            return nil
        }
        // A concurrent resource may still carry the cache from the previous poll.
        guard currentSnapshot.allowsReferences else { return nil }
        if kind == .project, let path = polledDocument?.path,
           descriptor.projectFilePath?.utf8.elementsEqual(path.utf8) != true { return nil }
        if let physicalTrack {
            guard kind == .track, let path = physicalTrack.projectPath,
                  polledDocument?.owns(physicalTrack.window) != false else { return nil }
            if let projectPath = currentProjectDescriptor?.projectFilePath,
               !path.utf8.elementsEqual(projectPath.utf8) { return nil }
        }
        if let physicalMixerStrip {
            guard kind == .mixerStrip, let path = physicalMixerStrip.projectPath,
                  polledDocument?.owns(physicalMixerStrip.window) != false,
                  let observedPath = currentProjectDescriptor?.projectFilePath,
                  path.utf8.elementsEqual(observedPath.utf8) else { return nil }
        }
        return bind(kind: kind, descriptor: descriptor, fingerprint: fingerprint,
                    physicalTrack: physicalTrack, physicalMixerStrip: physicalMixerStrip)
    }

    /// Return a current reference that this registry has already issued for the
    /// exact descriptor. This is intentionally lookup-only: a display label
    /// resolving during a read must never cause a new identity to be minted.
    func issuedReference(
        kind: TargetKind,
        descriptor: TargetDescriptor,
        fingerprint: String,
        snapshot: TargetRegistrySnapshot
    ) -> TargetReference? {
        guard snapshot.projectEpoch == projectEpoch,
              snapshot.topologyGeneration == topologyGeneration else {
            return nil
        }
        return bindings.values.first(where: {
            $0.kind == kind
                && $0.serverSessionID == serverSessionID
                && $0.projectEpoch == projectEpoch
                && $0.topologyGeneration == topologyGeneration
                && $0.descriptor == descriptor
                && (kind == .project || $0.descriptor.trackName.utf8.elementsEqual(descriptor.trackName.utf8))
                && (kind == .project ? $0.observedFingerprint == fingerprint
                    : $0.observedFingerprint.utf8.elementsEqual(fingerprint.utf8))
        })?.reference
    }

    func resolveCurrentProject(_ reference: TargetReference) -> TargetBinding? {
        guard let binding = resolve(reference),
              binding.kind == .project,
              let currentProjectDescriptor,
              binding.descriptor == currentProjectDescriptor,
              binding.observedFingerprint == currentProjectDescriptor.fingerprint else {
            return nil
        }
        return binding
    }

    func resolve(_ reference: TargetReference) -> TargetBinding? {
        guard hasValidFormat(reference),
              let binding = bindings[reference],
              reference.rawValue.hasPrefix("\(binding.kind.referencePrefix)_"),
              binding.serverSessionID == serverSessionID,
              binding.projectEpoch == projectEpoch,
              binding.topologyGeneration == topologyGeneration
        else {
            return nil
        }
        if let physicalTrack = binding.physicalTrack,
           let projectPath = currentProjectDescriptor?.projectFilePath {
            guard let heldPath = physicalTrack.projectPath,
                  heldPath.utf8.elementsEqual(projectPath.utf8) else { return nil }
        }
        if let physical = binding.physicalMixerStrip, let projectPath = currentProjectDescriptor?.projectFilePath,
           physical.projectPath?.utf8.elementsEqual(projectPath.utf8) != true { return nil }
        return binding
    }

    /// Rebind an existing `target_ref` to a new descriptor after the SERVER
    /// ITSELF verifiably changed the referenced track's identity fingerprint —
    /// currently a `logic_tracks rename` performed through this very ref and
    /// confirmed by read-back (State A). The causal chain (this server issued
    /// the verified mutation via this reference) proves the binding still names
    /// the same track, so we update it in place instead of letting the
    /// name-fingerprint drift check invalidate a track that was renamed via its
    /// own ref.
    ///
    /// Validity gates match `resolve` (session / project-epoch /
    /// topology-generation): an unknown or already-stale reference is a no-op —
    /// a stale binding is NEVER resurrected. The rebound binding preserves
    /// `reference`, `kind`, `serverSessionID`, `projectEpoch`,
    /// `topologyGeneration`, and `createdAt`, adopting only the new `descriptor`
    /// with `observedFingerprint = descriptor.fingerprint`.
    ///
    /// Deliberately server-only: user-initiated (non-server) renames, and any
    /// topology change made directly in Logic's UI, are NOT rebound — the server
    /// cannot prove it caused those, so the drift check MUST keep invalidating
    /// them (fail-closed). Dropping the track name from the fingerprint instead
    /// would forfeit that external-change protection; hence rebind-on-proof, not
    /// a thinner fingerprint.
    func rebind(_ reference: TargetReference, to descriptor: TargetDescriptor) {
        guard let existing = resolve(reference), existing.physicalTrack?.exposure?.isCurrent ?? true else { return }
        if existing.kind == .track, let physical = existing.physicalTrack {
            // A fresh ref can be issued after raw history changes the name. If
            // a verified rename through that fresh ref returns to an older name,
            // the older alias must not win subsequent issuance or regain write
            // authority. Retire only the exact same physical owner/scope; equal
            // names or indices on another owner do not establish continuity.
            let superseded = bindings.values.filter {
                $0.reference != reference && $0.kind == .track
                    && $0.serverSessionID == existing.serverSessionID
                    && $0.projectEpoch == existing.projectEpoch
                    && $0.topologyGeneration == existing.topologyGeneration
                    && $0.physicalTrack?.matches(physical) == true
                    && $0.descriptor.trackName.utf8.elementsEqual(descriptor.trackName.utf8)
                    && $0.observedFingerprint.utf8.elementsEqual($0.descriptor.fingerprint.utf8)
            }.map(\.reference)
            for alias in superseded { bindings.removeValue(forKey: alias) }
        }
        bindings[reference] = TargetBinding(
            reference: existing.reference,
            kind: existing.kind,
            serverSessionID: existing.serverSessionID,
            projectEpoch: existing.projectEpoch,
            topologyGeneration: existing.topologyGeneration,
            descriptor: descriptor,
            observedFingerprint: descriptor.fingerprint,
            pluginInsertIndex: existing.pluginInsertIndex,
            physicalTrack: existing.physicalTrack,
            physicalMixerStrip: existing.physicalMixerStrip,
            createdAt: existing.createdAt
        )
    }

    /// Retires only the track references whose physical carrier was positively
    /// contradicted. Unrelated references and the project descriptor survive.
    func retireTracks(contradictedBy observed: AXTrackBinding.StructuralContradictions) {
        guard !observed.isEmpty else { return }
        let retired = bindings.values.filter { binding in
            binding.kind == .track && binding.physicalTrack.map { observed.contradicts($0) } == true
        }.map(\.reference)
        for reference in retired { bindings.removeValue(forKey: reference) }
    }

    func bumpProjectEpoch(reason: String = "project_command") {
        // Every reference issued before is stale from here on; the reason says why, without names or paths.
        if !bindings.isEmpty { Log.info("Project references expired: \(reason) count=\(bindings.count)", subsystem: "project") }
        epochReason = reason
        descriptorBeforeTopologyChange = nil
        polledDocument = nil
        projectEpoch += 1
        bindings.removeAll(keepingCapacity: true)
        currentProjectDescriptor = nil
    }

    func bumpTopologyGeneration() {
        topologyGeneration += 1
        bindings.removeAll(keepingCapacity: true)
        // Creating a return must not make the next same-document observation
        // look like a project switch and invalidate its own removal receipt.
        if let currentProjectDescriptor { descriptorBeforeTopologyChange = currentProjectDescriptor }
        currentProjectDescriptor = nil
    }

    private func hasValidFormat(_ reference: TargetReference) -> Bool {
        guard let separator = reference.rawValue.firstIndex(of: "_") else { return false }
        let uuidString = String(reference.rawValue[reference.rawValue.index(after: separator)...])
        guard uuidString.count == 36, let uuid = UUID(uuidString: uuidString) else {
            return false
        }
        return uuid.uuidString.caseInsensitiveCompare(uuidString) == .orderedSame
    }
}
