import Foundation
import Darwin
import CoreMIDI
import MCP

struct QualificationDriveRequest: Sendable {
    let executableURL: URL
    let environment: [String: String]
    let expectedOperationCount: Int
    let operations: [OperationSpec]
    let expectedExecutableSHA256: String?

    init(
        executableURL: URL,
        environment: [String: String],
        expectedOperationCount: Int,
        operations: [OperationSpec] = [],
        expectedExecutableSHA256: String? = nil
    ) {
        self.executableURL = executableURL
        self.environment = environment
        self.expectedOperationCount = expectedOperationCount
        self.operations = operations
        self.expectedExecutableSHA256 = expectedExecutableSHA256
    }
}

struct QualificationWireFrame: Codable, Equatable, Sendable {
    enum Direction: String, Codable, Hashable, Sendable {
        case request
        case response
        case notification
    }

    let sequence: Int
    let direction: Direction
    let operationID: String
    let payload: String

    enum CodingKeys: String, CodingKey {
        case sequence
        case direction
        case operationID = "operation_id"
        case payload
    }
}

/// What a failed transport cycle's recovery confirmed, one verdict for each thing that is owed
/// back, each read on its own: playback stopped, the exact four-component playhead position, and
/// the control bar's original display mode. A whole-run stop later is none of these.
final class TransportRecoveryWitness: @unchecked Sendable {
    enum Verdict: Equatable, Sendable {
        case confirmed(String)
        case unconfirmed(String)

        var isConfirmed: Bool {
            if case .confirmed = self { return true }
            return false
        }

        var text: String {
            switch self {
            case .confirmed(let detail): "confirmed (\(detail))"
            case .unconfirmed(let detail): "unconfirmed (\(detail))"
            }
        }
    }

    private let lock = NSLock()
    private var stopped: Verdict?
    private var position: Verdict?
    private var mode: Verdict?

    var ran: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped != nil || position != nil
    }

    func record(stopped: Verdict, position: Verdict) {
        lock.lock(); defer { lock.unlock() }
        self.stopped = stopped
        self.position = position
    }

    func recordMode(_ verdict: Verdict) {
        lock.lock(); defer { lock.unlock() }
        mode = verdict
    }

    /// True when any verdict taken so far is not a confirmation.
    var unconfirmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return [stopped, position, mode].contains { $0.map { !$0.isConfirmed } ?? false }
    }

    var summary: String {
        lock.lock(); defer { lock.unlock() }
        return "recovery: stopped " + (stopped?.text ?? "not checked")
            + "; position " + (position?.text ?? "not checked")
            + (mode.map { "; display mode " + $0.text } ?? "")
    }
}

enum QualificationMutationRestorePolicy: Codable, Equatable, Sendable {
    enum Motion: String, Codable, Equatable, Sendable {
        case stopped
        case paused
        case moving
    }

    case trackNumeric(field: String)
    case trackBoolean(field: String)
    case trackName
    case trackSelection
    case transportMotion(expected: Motion)
    case transportToggle(field: String)
    case tempo
    case playheadStep(direction: Int)
    case playheadPosition
    case markerNames
    case ownedFileArtifact
    case trackCreate
    case trackDelete

    var isValid: Bool {
        switch self {
        case .trackNumeric(let field), .trackBoolean(let field), .transportToggle(let field):
            return !field.isEmpty
        case .playheadStep(let direction):
            return direction == -1 || direction == 1
        case .trackName, .trackSelection, .transportMotion, .tempo, .playheadPosition,
             .markerNames, .ownedFileArtifact, .trackCreate, .trackDelete:
            return true
        }
    }
}

struct QualificationMutationRestoreRecord: Codable, Equatable, Sendable {
    let operationID: String
    let preState: String
    let mutation: String
    let readback: String
    let restore: String
    let restoreReadback: String
    /// Actual precondition write and independent observation, absent for legacy/unstaged cycles.
    var stagingMutation: String? = nil
    var stagingReadback: String? = nil

    /// The name of the first reading in this record that says it did not HAPPEN, or nil when all
    /// three report a real one.
    ///
    /// Why this exists rather than leaning on `readbackFreshness`: that verdict is computed from
    /// the operation's own later readback, not from these three, and it short-circuits to
    /// `.admissible` for every verification policy that is not `.readbackRequired`.
    ///
    /// THE FIRST VERSION OF THIS COMMENT NAMED THE WRONG OPERATIONS, and a blind review caught it.
    /// It said `mixer.set_volume` and `mixer.set_pan` were `.none` and were "the only two
    /// operations this record is built for". Both halves were false. `OperationRegistry.swift`
    /// hardcodes `verification: .readbackRequired` for the whole `.logicMixer` block; the `.none`
    /// beside those rows is the **ConfirmationPolicy** — the tuple is
    /// `(OperationID, String, ConfirmationPolicy, TargetPolicy, Set<String>)`. And fourteen cycles
    /// in this file produce a `QualificationMutationRestoreRecord`, not two.
    ///
    /// The operations where freshness really is vacuous are in the TRANSPORT family —
    /// `transport.toggle_cycle` and `transport.set_tempo` are `.none` verification — and those read
    /// `logic://transport/state`, whose envelope carries neither `readable` nor `verified_empty`.
    /// It says so a different way: `unverified: true` with `source: "cache"`. So that is checked
    /// here too, or this guard would be absent from exactly the family it is the only defence for.
    ///
    /// What it checks is whether a reading OCCURRED, never whether it is fresh: staleness is a
    /// different complaint and has its own verdict.
    var readingThatDidNotHappen: String? {
        var readings = [("pre_state", preState), ("readback", readback), ("restore_readback", restoreReadback)]
        if let stagingReadback { readings.append(("staging_readback", stagingReadback)) }
        for (name, raw) in readings {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return "\(name): not readable as a JSON envelope"
            }
            if object["readable"] as? Bool == false { return "\(name): readable=false" }
            if object["ax_occluded"] as? Bool == true { return "\(name): ax_occluded=true" }
            // The transport envelope's own word for "this is not a reading of the live surface".
            if object["unverified"] as? Bool == true { return "\(name): unverified=true" }
            // THE FRESHNESS GATE'S OWN QUESTION, widened by exactly one step. These were two
            // checks and they disagreed on an absent rows key -- this one refused, that one waved
            // it through -- so whether a rowless readback was admissible depended on which gate
            // asked. Both were also blind to a DICTIONARY payload, which this subsystem reads.
            //
            // `showsNoRows` rather than `isEmpty(object["data"])` because a record carries no URI:
            // its three readings come from whichever resource the recipe used, and `logic://mixer`
            // publishes `strips` where `logic://tracks` publishes `data`. Asking only about `data`
            // called every mixer reading empty.
            if QualificationReadbackFreshness.showsNoRows(object),
               object["verified_empty"] as? Bool != true {
                return "\(name): empty without verified_empty"
            }
        }
        return nil
    }

    /// Compare the observed part of the resource, not the whole envelope. Refresh metadata and
    /// unrelated rows can change between reads; each recipe below checks the field it restored.
    private func restoreMatchesPreState(using policy: QualificationMutationRestorePolicy) -> Bool {
        guard let before = Self.envelope(preState),
              let after = Self.envelope(restoreReadback) else { return false }

        // Phase C deletion stages a track and recreates it with a new reference.
        if policy == .trackCreate {
            guard let old = Self.trackRefs(before), let restored = Self.trackRefs(after) else { return false }
            return before["complete"] as? Bool == after["complete"] as? Bool
                && Set(old) == Set(restored)
        }
        if policy == .trackDelete {
            guard let old = Self.trackRefs(before), let restored = Self.trackRefs(after) else { return false }
            return before["complete"] as? Bool == after["complete"] as? Bool
                && old.count == restored.count
                && Set(old).intersection(restored).count == old.count - 1
        }
        return Self.sameRecipeValue(policy, before, after) == true
    }

    /// A successful-looking write is not proof of a mutation. Compare the recipe's observable
    /// before and after the write, with the same track identity where the recipe addresses one.
    private func mutationMovedRecipeValue(using policy: QualificationMutationRestorePolicy) -> Bool {
        guard let before = Self.envelope(preState),
              let after = Self.envelope(readback) else { return false }
        if policy == .trackCreate || policy == .trackDelete {
            guard let old = Self.trackRefs(before), let changed = Self.trackRefs(after) else { return false }
            return before["complete"] as? Bool == after["complete"] as? Bool
                && old.count != changed.count && Set(old) != Set(changed)
        }
        // transportRestoreCycle records its pre-state from BEFORE its precondition stage: when the
        // transport already sits where the operation puts it, the recipe first moves it the other
        // way and throws if that did not happen. So a genuine readback can equal the pre-state, and
        // the write's movement is shown by the readback being where the operation puts the
        // transport, which the state just before the write never is.
        if case .transportMotion(let expected) = policy {
            return QualificationTransport.recordedTransportMotion(readback)?.policyValue == expected
        }
        if case .playheadStep(let direction) = policy {
            guard let old = QualificationTransport.freshRecordedExactStepPosition(preState),
                  let observed = QualificationTransport.freshRecordedExactStepPosition(readback),
                  QualificationTransport.freshRecordedExactStepPosition(restoreReadback) == old,
                  QualificationTransport.playheadStepMutationWasAttempted(mutation),
                  QualificationTransport.verifiedPlayheadGotoReply(restore, expectedPosition: old)
            else { return false }
            let stepOrigin: String
            switch (stagingMutation, stagingReadback) {
            case (nil, nil): stepOrigin = old
            case let (write?, reading?):
                let boundary = QualificationTransport.barBoundary(from: old)
                guard QualificationTransport.verifiedPlayheadGotoReply(write, expectedPosition: boundary),
                      let position = QualificationTransport.freshRecordedExactStepPosition(reading),
                      position == boundary, position != old
                else { return false }
                stepOrigin = position
            default: return false
            }
            return QualificationTransport.stepPosition(from: stepOrigin, direction: direction) == observed
        }
        return Self.sameRecipeValue(policy, before, after) == false
    }

    /// nil means the observation is malformed or belongs to another track, not a value change.
    private static func sameRecipeValue(
        _ policy: QualificationMutationRestorePolicy,
        _ before: [String: Any],
        _ after: [String: Any]
    ) -> Bool? {
        switch policy {
        case .trackNumeric(let field):
            guard let old = Self.track(before, index: 0),
                  let observed = Self.track(after, index: 0),
                  let oldRef = old["track_ref"] as? String, !oldRef.isEmpty,
                  let observedRef = observed["track_ref"] as? String, oldRef == observedRef,
                  let oldValue = QualificationTransport.RestorableValue(old[field]),
                  let observedValue = QualificationTransport.RestorableValue(observed[field]) else { return nil }
            return oldValue == observedValue
        case .trackBoolean(let field):
            guard let row = Self.selectedRowIndex(before),
                  let old = Self.track(before, index: row),
                  let observed = Self.track(after, index: row),
                  let oldRef = old["track_ref"] as? String, !oldRef.isEmpty,
                  let observedRef = observed["track_ref"] as? String, oldRef == observedRef,
                  let oldValue = old[field] as? Bool,
                  let observedValue = observed[field] as? Bool else { return nil }
            return oldValue == observedValue
        case .trackName:
            guard let row = Self.selectedRowIndex(before),
                  let old = Self.track(before, index: row),
                  let observed = Self.track(after, index: row),
                  let oldRef = old["track_ref"] as? String, !oldRef.isEmpty,
                  let observedRef = observed["track_ref"] as? String, oldRef == observedRef,
                  let oldValue = old["name"] as? String,
                  let observedValue = observed["name"] as? String else { return nil }
            return oldValue == observedValue
        case .trackSelection:
            guard let oldRows = before["data"] as? [[String: Any]],
                  let observedRows = after["data"] as? [[String: Any]],
                  oldRows.count > 1, observedRows.count > 1,
                  let oldFirstRef = oldRows[0]["track_ref"] as? String, !oldFirstRef.isEmpty,
                  let oldSecondRef = oldRows[1]["track_ref"] as? String, !oldSecondRef.isEmpty,
                  let observedFirstRef = observedRows[0]["track_ref"] as? String,
                  let observedSecondRef = observedRows[1]["track_ref"] as? String,
                  oldFirstRef == observedFirstRef, oldSecondRef == observedSecondRef,
                  let firstWasSelected = oldRows[0]["isSelected"] as? Bool
            else { return nil }
            let originalRef = firstWasSelected ? oldFirstRef : oldSecondRef
            guard let oldSelection = Self.selectedTrackRefs(oldRows),
                  let observedSelection = Self.selectedTrackRefs(observedRows),
                  oldSelection.contains(originalRef) else { return nil }
            return observedSelection == oldSelection
        case .transportMotion:
            guard let oldData = try? JSONSerialization.data(withJSONObject: before),
                  let observedData = try? JSONSerialization.data(withJSONObject: after),
                  let old = QualificationTransport.recordedTransportMotion(String(decoding: oldData, as: UTF8.self)),
                  let observed = QualificationTransport.recordedTransportMotion(String(decoding: observedData, as: UTF8.self)) else { return nil }
            return old == observed
        case .transportToggle(let field):
            guard let old = Self.transportState(before)?[field] as? Bool,
                  let observed = Self.transportState(after)?[field] as? Bool else { return nil }
            return old == observed
        case .tempo:
            guard let old = Self.transportState(before)?["tempo"] as? Double,
                  let observed = Self.transportState(after)?["tempo"] as? Double else { return nil }
            return old == observed
        case .playheadStep:
            guard let old = QualificationTransport.recordedExactStepPosition(before),
                  let observed = QualificationTransport.recordedExactStepPosition(after) else { return nil }
            return old == observed
        case .playheadPosition:
            guard let old = Self.bar(before), let observed = Self.bar(after) else { return nil }
            return old == observed
        case .markerNames:
            guard let old = Self.markerNames(before),
                  let observed = Self.markerNames(after) else { return nil }
            return old == observed
        case .ownedFileArtifact:
            guard let old = Self.ownedFileArtifact(before),
                  let observed = Self.ownedFileArtifact(after),
                  old.path == observed.path else { return nil }
            return old.exists == observed.exists
        case .trackCreate, .trackDelete:
            return nil
        }
    }

    var verifiedCycleShape: Bool {
        guard let operation = OperationID(rawValue: operationID),
              let policy = QualificationTransport.mutationRestorePolicy(for: operation) else {
            return false
        }
        return verifiedCycleShape(using: policy)
    }

    func verifiedCycleShape(using policy: QualificationMutationRestorePolicy) -> Bool {
        if case .transportMotion = policy {
            switch (stagingMutation, stagingReadback) {
            case (nil, nil):
                break
            case let (mutation?, readback?):
                guard Self.writeResponse(mutation),
                      QualificationTransport.recordedTransportMotion(readback) == .moving else {
                    return false
                }
            default:
                return false
            }
        }
        guard policy.isValid,
              readingThatDidNotHappen == nil,
              mutationMovedRecipeValue(using: policy),
              restoreMatchesPreState(using: policy) else { return false }
        if policy == .ownedFileArtifact {
            guard let readback = Self.envelope(readback),
                  let artifact = Self.ownedFileArtifact(readback) else { return false }
            return Self.ownedFileMutationResponse(mutation, expected: artifact)
                && Self.ownedFileRestoreResponse(restore, expectedPath: artifact.path)
        }
        return Self.writeResponse(mutation) && Self.writeResponse(restore)
    }

    private static func envelope(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func track(_ envelope: [String: Any], index: Int) -> [String: Any]? {
        guard let rows = envelope["data"] as? [[String: Any]], rows.indices.contains(index) else {
            return nil
        }
        return rows[index]
    }

    /// The row of the single selected track in `envelope`, nil when none or several are selected.
    /// The boolean and name recipes write the selected track, so the recipe's own record is read at
    /// that row; the identity check against the same row of the later reading stays.
    private static func selectedRowIndex(_ envelope: [String: Any]) -> Int? {
        guard let rows = envelope["data"] as? [[String: Any]] else { return nil }
        let selected = rows.indices.filter { (rows[$0]["isSelected"] as? Bool) == true }
        return selected.count == 1 ? selected[0] : nil
    }

    private static func selectedTrackRefs(_ rows: [[String: Any]]) -> [String]? {
        var selected: [String] = []
        for row in rows where (row["isSelected"] as? Bool) == true {
            guard let ref = row["track_ref"] as? String, !ref.isEmpty else { return nil }
            selected.append(ref)
        }
        return selected.sorted()
    }

    private static func transportState(_ envelope: [String: Any]) -> [String: Any]? {
        (envelope["data"] as? [String: Any])?["state"] as? [String: Any]
    }

    private static func bar(_ envelope: [String: Any]) -> Int? {
        guard let position = transportState(envelope)?["position"] as? String,
              let first = position.split(separator: ".").first else { return nil }
        return Int(first)
    }

    private static func markerNames(_ envelope: [String: Any]) -> [String]? {
        guard let rows = envelope["data"] as? [[String: Any]] else { return nil }
        let names = rows.compactMap { $0["name"] as? String }
        return names.count == rows.count ? names.sorted() : nil
    }

    /// A verifier-owned filesystem artifact is a valid observation only in one of two complete
    /// states: absent, or present with a non-empty independently checked manifest. This keeps a
    /// bare `exists:true` (or the operation's own manifest echoed back as if it were a read) from
    /// becoming Phase-B credit.
    private static func ownedFileArtifact(
        _ envelope: [String: Any]
    ) -> (path: String, exists: Bool, files: [String: String])? {
        guard envelope["source"] as? String == "host_filesystem",
              envelope["readable"] as? Bool == true,
              let data = envelope["data"] as? [String: Any],
              let path = data["path"] as? String, path.hasPrefix("/"),
              let exists = data["exists"] as? Bool,
              let verified = data["manifest_verified"] as? Bool,
              let files = data["files"] as? [[String: Any]] else { return nil }
        if !exists {
            guard !verified, files.isEmpty else { return nil }
            return (path, false, [:])
        }
        guard verified, let manifest = ownedFileManifest(files) else { return nil }
        return (path, true, manifest)
    }

    private static func ownedFileManifest(
        _ files: [[String: Any]]
    ) -> [String: String]? {
        guard !files.isEmpty else { return nil }
        var names = Set<String>()
        var manifest: [String: String] = [:]
        for file in files {
            guard let name = file["name"] as? String,
                  (try? SecureFD.validateComponent(name)) != nil,
                  names.insert(name).inserted,
                  let digest = file["sha256"] as? String,
                  digest.count == 64,
                  digest.utf8.allSatisfy({
                      (48...57).contains($0) || (97...102).contains($0)
                  }) else { return nil }
            manifest[name] = digest
        }
        guard names == Set(SupportBundleBuilder.fileNames) else { return nil }
        return manifest
    }

    private static func ownedFileMutationResponse(
        _ raw: String,
        expected: (path: String, exists: Bool, files: [String: String])
    ) -> Bool {
        guard expected.exists,
              let response = envelope(raw),
              response["state"] as? String == "A",
              response["bundle_path"] as? String == expected.path,
              let rows = response["files"] as? [[String: Any]],
              ownedFileManifest(rows) == expected.files else { return false }
        return true
    }

    private static func ownedFileRestoreResponse(_ raw: String, expectedPath: String) -> Bool {
        guard let response = envelope(raw) else { return false }
        return response["state"] as? String == "A"
            && response["verified"] as? Bool == true
            && response["write_attempted"] as? Bool == true
            && response["operation"] as? String == "host_filesystem.remove_owned_support_bundle"
            && response["path"] as? String == expectedPath
    }

    private static func trackRefs(_ envelope: [String: Any]) -> [String]? {
        guard let rows = envelope["data"] as? [[String: Any]] else { return nil }
        let refs = rows.compactMap { $0["track_ref"] as? String }
        return refs.count == rows.count ? refs : nil
    }

    private static func writeResponse(_ raw: String) -> Bool {
        guard let response = envelope(raw) else { return false }
        if let state = response["state"] as? String { return state == "A" || state == "B" }
        return response["success"] as? Bool == true
    }

    enum CodingKeys: String, CodingKey {
        case operationID = "operation_id"
        case preState = "pre_state"
        case mutation
        case readback
        case restore
        case restoreReadback = "restore_readback"
        case stagingMutation = "staging_mutation"
        case stagingReadback = "staging_readback"
    }
}

struct QualificationHandshake: Equatable, Sendable {
    let protocolVersion: String
    let serverName: String
    let serverVersion: String

    var isValid: Bool {
        !protocolVersion.isEmpty && !serverName.isEmpty && !serverVersion.isEmpty
    }
}

struct QualificationHealth: Equatable, Sendable {
    let logicProRunning: Bool
    let logicProVersion: String
    let logicProBundleID: String
    let logicProVariant: String
    let logicProUILocale: String
    let processMetadataResolved: Bool
    let variants: [QualificationVariantAvailability]

    var isValid: Bool {
        !logicProVersion.isEmpty
            && !logicProVariant.isEmpty
            && QualificationLocale(rawValue: logicProUILocale) != nil
            && availabilityObservation != nil
    }

    var identifiesLiveLogic: Bool {
        logicProRunning && processMetadataResolved && logicProVersion != "unknown"
    }

    var availabilityObservation: QualificationAvailabilityObservation? {
        guard let activeVariant = Self.qualificationVariant(logicProVariant),
              let uiLocale = QualificationLocale(rawValue: logicProUILocale),
              variants.contains(where: {
                  $0.variant == activeVariant
                      && $0.bundleID == logicProBundleID
                      && $0.running
              }) else {
            return nil
        }
        return QualificationAvailabilityObservation(
            activeBundleID: logicProBundleID,
            activeVariant: activeVariant,
            logicUILocale: uiLocale,
            variants: variants
        )
    }

    private static func qualificationVariant(_ value: String) -> LogicVariant? {
        switch value {
        case LogicProVariant.desktop.rawValue: .desktop
        case LogicProVariant.creatorStudio.rawValue: .creatorStudio
        default: nil
        }
    }
}

struct QualificationTraceEntry: Equatable, Sendable {
    let traceID: String
    let operationID: String
    let phaseCount: Int
    let readbackState: String?
}

struct QualificationTraceList: Equatable, Sendable {
    let traces: [QualificationTraceEntry]
}

struct QualificationTraceDetail: Equatable, Sendable {
    let traceID: String
    let operationID: String
    let phases: [String]
}

/// A live read was prepared from admissible, request-owned evidence, but that evidence did not
/// contain the physical target the operation requires. This marker is internal transport state,
/// not something an operation response can claim for itself.
enum QualificationLiveFixturePrecondition: Equatable, Sendable {
    case mixerOutputTarget
    case mixerInputBusTarget
    case mixerOccupiedSend
    case pluginHostManifestTarget
    case pluginReadableParameter
    case pluginChannelEQ
    case pluginPlannableParameter
    /// #1906: offline_read reads the fixture's file, so the fixture must be saved at a path.
    case savedFixtureProject

    var reason: String {
        switch self {
        case .savedFixtureProject:
            "requires the fixture project saved to a .logicx file, so offline_read can read that file"
        case .mixerOutputTarget:
            "requires a current physical Mixer target with a typed output observation"
        case .mixerInputBusTarget:
            "requires a current physical Mixer target with a typed bus-input observation"
        case .mixerOccupiedSend:
            "requires an occupied Send in the fresh read-only strip census"
        case .pluginHostManifestTarget:
            "requires an occupied catalog-supported plug-in insert in the current Logic project"
        case .pluginReadableParameter:
            "requires an occupied plug-in insert with a catalog-backed readable parameter"
        case .pluginChannelEQ:
            "requires an occupied Channel EQ insert in the current Logic project"
        case .pluginPlannableParameter:
            "requires an occupied plug-in insert with a catalog-backed plannable parameter"
        }
    }
}

struct QualificationOperationResult: Equatable, Sendable {
    let operationID: String
    let tool: String
    let command: String
    let mutability: Mutability
    let requestID: String?
    let responseData: Data?
    let isError: Bool?
    let state: String?
    let error: String?
    /// The refusal's actionable half. Captured because the deferral used to guess a cause the
    /// operation had already named -- see `operationUnavailable` below.
    let hint: String?
    let reason: String?
    let writeAttempted: Bool?
    let rowSelectionWriteAttempted: Bool?
    let rowSelectionRestored: Bool?
    let readbackSource: String?
    let readbackRequestID: String?
    let readbackData: Data?
    /// The operation contract is carried with the captured readback so that an independent read
    /// can apply a live-freshness requirement only when this operation actually promises one.
    let verification: VerificationPolicy
    let deadline: DeadlineClass
    let failureReason: String?
    let liveFixturePrecondition: QualificationLiveFixturePrecondition?
    /// ADR-001-c / #373 Phase B evidence: the verified write-and-restore cycle for a MUTATING
    /// operation, or nil when no recipe ran. Each recipe refuses rather than returning a record
    /// for a cycle whose own checks did not verify; `verifiedCycleShape` rechecks its recorded proof.
    let mutationRestore: QualificationMutationRestoreRecord?
    /// Why a Phase-B recipe that RAN produced no record. Nil when no recipe exists for the
    /// operation — the two are different facts and the deferral below says which.
    let mutationRestoreRefusal: String?

    init(
        operationID: String,
        tool: String,
        command: String,
        mutability: Mutability,
        requestID: String?,
        responseData: Data?,
        isError: Bool?,
        state: String?,
        error: String?,
        hint: String?,
        reason: String? = nil,
        writeAttempted: Bool?,
        rowSelectionWriteAttempted: Bool? = nil,
        rowSelectionRestored: Bool? = nil,
        readbackSource: String?,
        readbackRequestID: String?,
        readbackData: Data?,
        verification: VerificationPolicy = .none,
        deadline: DeadlineClass = .short,
        failureReason: String?,
        liveFixturePrecondition: QualificationLiveFixturePrecondition? = nil,
        mutationRestore: QualificationMutationRestoreRecord? = nil,
        mutationRestoreRefusal: String? = nil
    ) {
        self.operationID = operationID
        self.tool = tool
        self.command = command
        self.mutability = mutability
        self.requestID = requestID
        self.responseData = responseData
        self.isError = isError
        self.state = state
        self.error = error
        self.hint = hint
        self.reason = reason
        self.writeAttempted = writeAttempted
        self.rowSelectionWriteAttempted = rowSelectionWriteAttempted
        self.rowSelectionRestored = rowSelectionRestored
        self.readbackSource = readbackSource
        self.readbackRequestID = readbackRequestID
        self.readbackData = readbackData
        self.verification = verification
        self.deadline = deadline
        self.failureReason = failureReason
        self.liveFixturePrecondition = liveFixturePrecondition
        self.mutationRestore = mutationRestore
        self.mutationRestoreRefusal = mutationRestoreRefusal
    }

    var responseArtifactData: Data? {
        guard let requestID,
              let responseData,
              let isError,
              let payload = String(data: responseData, encoding: .utf8) else {
            return nil
        }
        return Self.encoded(QualificationOperationResponseArtifact(
            operationID: operationID,
            tool: tool,
            command: command,
            requestID: requestID,
            isError: isError,
            payload: payload
        ))
    }

    var responseSHA256: String? {
        responseArtifactData.map(SupportBundleBuilder.sha256)
    }

    var readbackArtifactData: Data? {
        guard let readbackSource,
              let readbackRequestID,
              let readbackData,
              let payload = String(data: readbackData, encoding: .utf8) else {
            return nil
        }
        return Self.encoded(QualificationReadbackArtifact(
            source: readbackSource,
            requestID: readbackRequestID,
            payload: payload
        ))
    }

    var readback: QualificationReadbackEvidence? {
        guard let readbackSource, let readbackRequestID, let readbackArtifactData else { return nil }
        return QualificationReadbackEvidence(
            source: readbackSource,
            requestID: readbackRequestID,
            // A mutating deferral (e.g. a consent-gated zero-write refusal, #413)
            // must NOT claim its nested readback verified — only a passed
            // qualification does.
            verified: status == .passed,
            sha256: SupportBundleBuilder.sha256(readbackArtifactData)
        )
    }

    /// The case's statement of this operation's write cycle (#984), or nil when no record exists.
    ///
    /// `verified` is true when the restore was READ BACK and MATCHED the original under the
    /// recipe's comparison rule. Not `status == .passed`,
    /// which is what `readback` uses: a cycle whose restore verified is still that when the
    /// operation's own readback was inadmissible, and the credit rule checks the status itself.
    var restore: QualificationRestoreEvidence? {
        guard let record = mutationRestore,
              let digest = try? QualificationRunner.recordDigest(record) else { return nil }
        return QualificationRestoreEvidence(
            recordSHA256: digest,
            verified: record.verifiedCycleShape
        )
    }

    var status: QualificationStatus {
        if failureReason != nil || responseData == nil || readbackArtifactData == nil {
            return .failed
        }
        switch mutability {
        case .readOnly:
            guard readbackFreshness.isAdmissible else { return .notQualified }
            guard isError == false else { return .notQualified }
            switch semanticReadbackValidated {
            case .some(true): return .passed
            case .some(false): return .notQualified
            case .none: return .protocolSmoke
            }
        case .mutating:
            // ADR-001-c / #373 Phase B. A verified write-and-restore cycle is the ONLY thing that
            // promotes a mutating operation here, and `mutationRestore` is non-nil only when every
            // step of that cycle held: the mutation moved the independently observed state, and the
            // restore returned it exactly, both read back from `logic://tracks` rather than from
            // the write's own answer. The record type has no failure case, so a cycle that did not
            // verify produces nothing for this branch to see.
            // No `record.operationID == operationID` check here, deliberately. It was written and
            // then removed: a mutation that dropped it left every test green, because a foreign
            // record cannot be attached in the first place — `phaseBRecord` is declared inside one
            // sweep iteration and written only by that iteration's own recipe. A guard nothing can
            // trip is not a guard, and defending it in a comment is worse than the structure that
            // actually holds. If records ever arrive from somewhere other than the sweep, this is
            // the line to add back WITH a seam that can exercise it.
            //
            // THE OPERATION'S OWN PROBE IS CHECKED FIRST, and getting this order wrong was the
            // defect. A Phase-B record used to promote the operation before anything looked at the
            // probe, so an injected fault — a timeout, a partial state — was LAUNDERED by a recipe
            // that happened to succeed beside it: the recipe's own play/stop calls are unaffected
            // by a fault armed for the no-write probe, so the record existed and the operation read
            // `.passed` while its own answer was State C. Four fault-injection tests caught it.
            //
            // A recipe can supply evidence the probe never had. It cannot vouch for the probe.
            guard expectedZeroWriteRefusalObserved else { return .failed }
            // A successful write that carries an inadmissible live readback has not been
            // confirmed. Keep the existing no-write deferrals untouched.
            if isError == false, !readbackFreshness.isAdmissible { return .notQualified }
            // Freshness is required of the recipe's readback too: a cycle read through a stale or
            // partial resource is the same unverified claim with more steps.
            //
            // And freshness is not enough on its own. `readbackFreshness` is computed from the
            // operation's LATER readback and returns `.admissible` unconditionally for any policy
            // that is not `.readbackRequired` — `transport.toggle_cycle` and `transport.set_tempo`
            // among them. So the record's own readings are inspected here for whether a reading
            // happened at all, which is a question freshness never asks. The recorded restore is
            // compared with the pre-state under the recipe's observable as well.
            if let record = mutationRestore, readbackFreshness.isAdmissible {
                return record.verifiedCycleShape ? .passed : .notQualified
            }
            return .notQualified
        }
    }

    /// Scope is an operation property, not a verdict from this particular run.
    ///
    /// The live probe deliberately sends `__adr001b_no_write_probe` for every
    /// mutating operation. It can observe the fail-closed refusal, but it
    /// cannot establish that the operation's success path works.
    var liveGateScope: QualificationLiveGateScope {
        switch mutability {
        case .readOnly: .inScope
        case .mutating: .outOfScope
        }
    }

    /// The observed zero-write refusal expected from a mutating probe.
    ///
    /// Kept available to the live-gate report so a missing refusal is reported
    /// as the reason for failure rather than as an unexplained operation ID.
    var expectedZeroWriteRefusalObserved: Bool {
        let expectedError: Bool
        if let id = OperationID(rawValue: operationID),
           QualificationTransport.consentFirstMutationProbeOperationIDs.contains(id) {
            expectedError = error == "consent_required" || error == "invalid_params"
        } else {
            expectedError = error == "invalid_params"
        }
        return isError == true
            && state == "C"
            && expectedError
            && writeAttempted == false
    }

    var verified: Bool { status == .passed }

    /// An input the harness did not provide, but which the operation says it
    /// needs. This is deliberately an exact operation-and-refusal match: a
    /// different refusal from one of these operations is a product failure,
    /// not a generic exemption.
    var liveGateUnmetOperationPrecondition: String? {
        guard isError == true else { return nil }
        switch OperationID(rawValue: operationID) {
        case .audioAnalyzeSpectrum:
            guard error == "invalid_params" else { return nil }
            guard hint == "analyze_spectrum requires non-empty string 'path'" else { return nil }
            return "requires non-empty string 'path'"
        case .audioRecommendEQ:
            guard error == "invalid_params" else { return nil }
            guard hint == "recommend_eq requires non-empty string 'path'" else { return nil }
            return "requires non-empty string 'path'"
        case .audioRecommendCompressor:
            guard error == "invalid_params" else { return nil }
            guard hint == "recommend_compressor requires non-empty string 'path'" else { return nil }
            return "requires non-empty string 'path'"
        case .pluginsGetParametersVerified:
            // It reads over the OSC surface, which the live gate does not set up.
            guard error == "invalid_params", writeAttempted == false else { return nil }
            guard hint == "get_parameters_verified requires target_ref (an insert's ins_, or a track's trk_ with insert)" else { return nil }
            return "requires an occupied plug-in insert and Logic's OSC surface"
        case .projectOfflineRead:
            // #1910: offline_read reads a Logic-saved project file the caller names. The live gate
            // has no host-independent .logicx to hand it, so a missing path is an unmet operation
            // precondition, counted apart from passes. Its read is covered by the offline editor tests.
            guard error == "invalid_params" else { return nil }
            guard hint == "offline_read requires an absolute .logicx project path" else { return nil }
            return "requires an absolute .logicx project path"
        case .systemClearTraces:
            guard error == "invalid_params" else { return nil }
            guard hint == "clear_traces requires 'confirmed:true' because it destroys in-process diagnostic evidence"
            else { return nil }
            return "requires 'confirmed:true'"
        case .midiReadSelectedRegionEvents:
            guard state == "C",
                  error == "selected_region_event_read_unavailable",
                  writeAttempted == false,
                  rowSelectionWriteAttempted == false,
                  rowSelectionRestored == false else { return nil }
            switch reason {
            case "selection_scope_incomplete": return "requires a complete selected Arrange-region scope"
            case "no_region_selected": return "requires exactly one selected MIDI region"
            default: return nil
            }
        default:
            return nil
        }
    }

    /// An environmental prerequisite, distinct from an operation input. As
    /// above, the exact refusal is part of the classification so a new error
    /// from the same operation stays visible as a failure.
    var liveGateUnmetEnvironmentalPrecondition: String? {
        guard isError == true else { return nil }
        // #966: the planner reads a retained inspection, and an unsaved project's inspections are
        // never retained. The dispatcher names that cause apart from unknown or expired handles.
        if OperationID(rawValue: operationID) == .projectPlanSessionRepair
            || OperationID(rawValue: operationID) == .projectOrganizePlan {
            guard error == "stale_snapshot",
                  hint == ProjectDispatcher.planSessionRepairUnboundProjectHint else { return nil }
            return "requires a project saved to a file, so its session inspection is retained"
        }
        if OperationID(rawValue: operationID) == .tracksListLibrary {
            guard error == HonestContract.FailureError.libraryPanelUnavailable.rawValue,
                  hint == AccessibilityChannel.libraryListPanelUnavailableHint else { return nil }
            return "requires an exact open Library panel with readable inventory"
        }
        switch OperationID(rawValue: operationID) {
        case .mixerGetOutputVerified
            where liveFixturePrecondition == .mixerOutputTarget
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "get_output_verified requires a current physical Mixer target_ref; no track/index selectors or write inputs are accepted":
            return liveFixturePrecondition?.reason
        case .mixerGetInputBusVerified
            where liveFixturePrecondition == .mixerInputBusTarget
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "get_input_bus_verified requires a current physical Mixer target_ref; no track/index selectors or write inputs are accepted":
            return liveFixturePrecondition?.reason
        case .mixerGetSendDestinationVerified
            where liveFixturePrecondition == .mixerOccupiedSend
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "get_send_destination_verified requires a current physical Mixer target_ref; no track/index selectors or write inputs are accepted":
            return liveFixturePrecondition?.reason
        case .mixerGetSendBypassVerified
            where liveFixturePrecondition == .mixerOccupiedSend
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "An exact physical Mixer target_ref and occupied source-census ordinal are required":
            return liveFixturePrecondition?.reason
        case .pluginsGetHostParameterManifest
            where liveFixturePrecondition == .pluginHostManifestTarget
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "get_host_parameter_manifest requires an occupied insert target_ref and non-empty expected_build_fingerprint; it accepts no write inputs":
            return liveFixturePrecondition?.reason
        case .pluginsGetParamVerified
            where liveFixturePrecondition == .pluginReadableParameter
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "get_param_verified requires an occupied insert target_ref; scalar reads also require a named param. No value, mode or confirmation is accepted":
            return liveFixturePrecondition?.reason
        case .pluginsGetChannelEQStateVerified
            where liveFixturePrecondition == .pluginChannelEQ
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "get_channel_eq_state_verified requires an occupied insert target_ref; scalar reads also require a named param. No value, mode or confirmation is accepted":
            return liveFixturePrecondition?.reason
        case .pluginsPlanParameterChanges
            where liveFixturePrecondition == .pluginPlannableParameter
                && state == "C" && writeAttempted == false && error == "invalid_params"
                && hint == "plan_parameter_changes requires an occupied insert target_ref; scalar reads also require a named param. No value, mode or confirmation is accepted":
            return liveFixturePrecondition?.reason
        case .projectOfflineRead
            where liveFixturePrecondition == .savedFixtureProject
                && state == "C" && error == "element_not_found"
                && hint == "no project at \(QualificationTransport.offlineReadUnsavedFixtureProbePath)":
            return liveFixturePrecondition?.reason
        case .tracksScanPluginPresets
            where error == HonestContract.FailureError.pluginWindowUnavailable.rawValue
                && hint == AccessibilityChannel.pluginWindowUnavailableHint:
            return "requires an open plugin window with a Setting dropdown"
        default:
            return nil
        }
    }

    /// The outcome used by the live qualification gate. A response-only oracle is reported as
    /// protocol smoke rather than promoted or mislabeled as a product failure. Other non-passing
    /// read-only observations fail unless the operation names an exact missing operation or
    /// environmental prerequisite; neither prerequisite kind is counted as a pass.
    var liveGateDisposition: QualificationLiveGateDisposition {
        if status == .failed { return .failed }
        switch liveGateScope {
        case .inScope:
            if status == .passed { return .passed }
            // A response-only oracle deliberately withholds independent semantic credit. Its
            // shape/domain validation still ran, so this is neither a pass nor a product failure;
            // keep it visible as the status it actually earned. Refusals, mismatches and missing
            // responses do not reach `.protocolSmoke` and continue through the failure paths.
            if status == .protocolSmoke { return .protocolSmoke }
            if liveGateUnmetOperationPrecondition != nil {
                return .notExercisableWithoutPreconditions
            }
            if liveGateUnmetEnvironmentalPrecondition != nil {
                return .environmentalPrecondition
            }
            return .failed
        case .outOfScope:
            return .outOfScope
        }
    }

    /// Where a refusal says it stopped, read from the response itself.
    var refusalPhase: String? { Self.refusalString("plugin_view_switch_phase", in: responseData) }

    /// What a refusal says it saw, read from the response itself.
    var refusalObservation: String? { Self.refusalString("what_was_observed", in: responseData) }

    private static func refusalString(_ key: String, in data: Data?) -> String? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object[key] as? String
    }

    /// A diagnostic reason for a failed live-gate disposition, derived only
    /// from the captured request, readback, and response observations.
    var liveGateFailureReason: String? {
        guard liveGateDisposition == .failed else { return nil }
        if let failureReason { return failureReason }
        if responseData == nil {
            return "operation request produced no response"
        }
        if readbackArtifactData == nil {
            return "independent readback produced no response"
        }
        switch mutability {
        case .mutating:
            guard !expectedZeroWriteRefusalObserved else {
                return "mutating operation produced a failed observation after its zero-write refusal"
            }
            return "operation request missing expected typed zero-write refusal "
                + "(is_error=\(Self.observed(isError)), state=\(Self.observed(state)), "
                + "error=\(Self.observed(error)), write_attempted=\(Self.observed(writeAttempted)))"
        case .readOnly:
            if isError != false {
                return "operation request returned a refusal: "
                    + Self.unavailableDetail(
                        error: error, hint: hint, reason: reason,
                        phase: refusalPhase, observed: refusalObservation)
            }
            if let reason = readbackFreshness.refusalReason {
                return "independent readback was not admissible: \(reason)"
            }
            if let deferred = QualificationSemanticReadbackValidator.independentReadbackDeferral(
                for: operationID,
                readbackSource: readbackSource
            ) {
                return deferral?.detail ?? deferred.detail
            }
            switch semanticReadbackValidated {
            case .some(false):
                return "semantic readback mismatch: response did not match its independent readback"
            case .none:
                return "in-scope read has no operation-specific semantic validator"
            case .some(true):
                return "in-scope read did not reach a passing qualification"
            }
        }
    }

    var verificationKind: QualificationVerificationKind {
        switch status {
        // A MUTATING pass and a READ pass are opposite evidence and must not share a kind. A read
        // passes because its response agreed with an independent readback, so its probe SUCCEEDED.
        // A mutating operation passes because a write-and-restore cycle was recorded and its probe
        // was REFUSED fail-closed -- `expectedZeroWriteRefusalObserved`, which requires
        // `isError == true`. Filing both as `semanticReadback` sent every mutating pass into a
        // shape rule that requires `operationIsError == false`, so the verifier rejected the whole
        // class while the runner kept reporting it passed. Nothing noticed: no test had ever put a
        // mutation-restore record through verification.
        // `mutationRestore != nil`, not `mutability == .mutating`. A verified write cycle is a
        // case that RESTS ON a recorded cycle; being a mutating operation is not the same claim.
        // The first version branched on mutability and turned every mutating pass into a cycle
        // case, including ones that never recorded one -- which the verifier then rejected for
        // lacking the record they never had.
        case .passed: mutationRestore != nil ? .verifiedWriteCycle : .semanticReadback
        case .protocolSmoke: .protocolSmoke
        default: .typedDeferral
        }
    }

    var deferral: QualificationDeferral? {
        if status == .notQualified,
           isError == false,
           let reason = readbackFreshness.refusalReason {
            return QualificationDeferral(
                code: .semanticMismatch,
                detail: reason
            )
        }
        switch status {
        case .notQualified where mutability == .mutating:
            // A record EXISTS and the operation still did not qualify: the cycle verified but its
            // independent readback was not admissible. Saying "requires an operation-specific
            // recipe" here would be false — one ran, and succeeded. Measured 2026-09-14: this is
            // what `mixer.set_volume` / `mixer.set_pan` hit, because `logic://mixer` reports its
            // provenance under `data_source` while the freshness gate reads `source` (which
            // `logic://tracks` does emit), so the envelope reads as not-live.
            if mutationRestore != nil, let reason = readbackFreshness.refusalReason {
                return QualificationDeferral(
                    code: .semanticMismatch,
                    detail: "a Phase-B write-and-restore cycle VERIFIED, but its independent "
                        + "readback was not admissible: \(reason)"
                )
            }
            if let refusal = mutationRestoreRefusal {
                return QualificationDeferral(
                    code: .liveMutationNotRun,
                    detail: "a Phase-B write-and-restore recipe RAN and refused: \(refusal)"
                )
            }
            return QualificationDeferral(
                code: .liveMutationNotRun,
                detail: "deferred to ADR-001-c: live mutation requires an operation-specific fixture and independent readback"
            )
        case .notQualified where isError == false && semanticReadbackValidated == false:
            if let deferred = QualificationSemanticReadbackValidator.independentReadbackDeferral(
                for: operationID,
                readbackSource: readbackSource
            ) {
                return QualificationDeferral(
                    code: .semanticMismatch,
                    detail: "response/readback protocol consistency check failed; \(deferred.detail)"
                )
            }
            return QualificationDeferral(
                code: .semanticMismatch,
                detail: "read-only response did not match its operation-specific independent readback"
            )
        case .notQualified where error == HonestContract.FailureError.commandNotExposed.rawValue:
            return QualificationDeferral(
                code: .notExposedInProductionContract,
                detail: "the production MCP contract does not expose this operation; no probe "
                    + "parameter can qualify it while its feature flag is off"
            )
        case .notQualified:
            return QualificationDeferral(
                code: .operationUnavailable,
                // This used to assert one cause for every shortfall: that the probe sends `[:]`
                // and the operation refused for want of a parameter. That is true for some and
                // false for others, and the attestation had no way to tell them apart.
                //
                // Measured 2026-08-24: `tracks.list_library` takes NO parameters and its refusal
                // names the unavailable Library panel rather than a missing request parameter;
                // `tracks.scan_plugin_presets` refuses with a typed missing-plugin-window receipt.
                // Both name their precondition exactly. The old text sent whoever read the
                // attestation to check probe parameters that do not exist for those operations,
                // while the operation had already said what it needed.
                //
                // So the detail now carries what the operation said. The generic sentence remains
                // only for a refusal that named nothing, which is the one case where a category
                // guess is all there is.
                detail: Self.unavailableDetail(error: error, hint: hint, reason: reason)
            )
        case .protocolSmoke:
            if let deferred = QualificationSemanticReadbackValidator.independentReadbackDeferral(
                for: operationID,
                readbackSource: readbackSource
            ) {
                return deferred
            }
            return QualificationDeferral(
                code: .semanticValidatorUnavailable,
                detail: "protocol transport succeeded without an operation-specific semantic validator"
            )
        default:
            return nil
        }
    }

    /// The refusal in the operation's own words when it gave any, and a stated absence otherwise.
    ///
    /// Kept deliberately literal: an attestation is read by someone deciding whether a shortfall is
    /// their environment or the product, and a paraphrase is where that distinction goes missing.
    ///
    /// A refusal can also name where it stopped (`plugin_view_switch_phase`) and what it saw
    /// (`what_was_observed`) without naming a precondition. Those are quoted too: a failure that
    /// arrives as a bare code cannot be told from a rate defect, and an intermittent one is lost.
    /// A typed `reason` code (`midi.read_selected_region_events` refuses with one and no hint) is
    /// quoted the same way, so the refused precondition is named in the log.
    /// Quoting them changes only the text; it never moves a refusal out of `.failed`.
    static func unavailableDetail(
        error: String?, hint: String?, reason reasonCode: String? = nil,
        phase: String? = nil, observed: String? = nil
    ) -> String {
        let code = error?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = hint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let phaseText = phase?.trimmingCharacters(in: .whitespacesAndNewlines)
        let observedText = observed?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reasonText = reasonCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        var named = ""
        if let reasonText, !reasonText.isEmpty { named += " [reason `\(reasonText)`]" }
        if let phaseText, !phaseText.isEmpty { named += " [phase `\(phaseText)`]" }
        if let observedText, !observedText.isEmpty { named += " [observed: \(observedText)]" }
        switch (code?.isEmpty == false ? code : nil, reason?.isEmpty == false ? reason : nil) {
        case let (.some(code), .some(reason)):
            return "read-only operation refused with `\(code)`: \(reason)" + named
        case let (.some(code), .none):
            if let reasonText, !reasonText.isEmpty {
                return "read-only operation refused with `\(code)`" + named
            }
            return "read-only operation refused with `\(code)` and named no precondition" + named
        case let (.none, .some(reason)):
            return "read-only operation did not return a successful typed response: \(reason)"
        case (.none, .none):
            return "read-only operation did not return a successful typed response and named "
                + "neither an error code nor a precondition"
        }
    }

    private var semanticReadbackValidated: Bool? {
        guard mutability == .readOnly,
              let responseData,
              let readbackData else {
            return nil
        }
        return QualificationSemanticReadbackValidator.validate(
            operationID: operationID,
            responseData: responseData,
            readbackData: readbackData,
            readbackSource: readbackSource
        )
    }

    private var readbackFreshness: QualificationReadbackFreshness.Verdict {
        guard let readbackData else { return .cacheAgeUnknown }
        return QualificationReadbackFreshness.verdict(
            for: readbackData,
            uri: readbackSource,
            verification: verification,
            deadline: deadline
        )
    }

    private static func encoded<Value: Encodable>(_ value: Value) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(value)
    }

    private static func observed(_ value: String?) -> String {
        value ?? "not observed"
    }

    private static func observed(_ value: Bool?) -> String {
        value.map(String.init) ?? "not observed"
    }
}

enum QualificationLiveGateScope: String, Sendable {
    case inScope = "in_scope"
    case outOfScope = "out_of_scope"
}

enum QualificationLiveGateDisposition: String, Sendable {
    case passed
    case protocolSmoke = "protocol_smoke"
    case outOfScope = "out_of_scope"
    case notExercisableWithoutPreconditions = "not_exercisable_without_preconditions"
    case environmentalPrecondition = "environmental_precondition"
    case failed
}

/// The human-readable accounting for the real-process live qualification test.
///
/// It deliberately does not alter `QualificationStatus`, which is also used by
/// the release-attestation and waiver machinery. The direct live gate needs a
/// direct interpretation: product failures and semantic mismatches fail, a successful
/// response-only check remains explicitly `protocol_smoke`, and mutating success paths are
/// excluded unless they carry their separate write-and-restore evidence.
struct QualificationLiveGateSummary: Equatable, Sendable {
    struct Failure: Equatable, Sendable {
        let operationID: String
        let failureReason: String
    }

    struct Prerequisite: Equatable, Sendable {
        let operationID: String
        let reason: String
    }

    let total: Int
    let inScopePassed: Int
    let protocolSmoke: Int
    let outOfScope: Int
    let mutatingOperationCount: Int
    let notExercisableWithoutPreconditions: [Prerequisite]
    let environmentalPreconditions: [Prerequisite]
    let failures: [Failure]

    init(operationResults: [QualificationOperationResult]) {
        total = operationResults.count
        mutatingOperationCount = operationResults.filter {
            $0.liveGateScope == .outOfScope
        }.count
        inScopePassed = operationResults.filter {
            $0.liveGateDisposition == .passed
        }.count
        protocolSmoke = operationResults.filter {
            $0.liveGateDisposition == .protocolSmoke
        }.count
        outOfScope = operationResults.filter {
            $0.liveGateDisposition == .outOfScope
        }.count
        notExercisableWithoutPreconditions = operationResults
            .filter { $0.liveGateDisposition == .notExercisableWithoutPreconditions }
            .sorted { $0.operationID < $1.operationID }
            .map { operation in
                guard let reason = operation.liveGateUnmetOperationPrecondition else {
                    preconditionFailure("An unmet operation precondition must retain its reason")
                }
                return Prerequisite(operationID: operation.operationID, reason: reason)
            }
        environmentalPreconditions = operationResults
            .filter { $0.liveGateDisposition == .environmentalPrecondition }
            .sorted { $0.operationID < $1.operationID }
            .map { operation in
                guard let reason = operation.liveGateUnmetEnvironmentalPrecondition else {
                    preconditionFailure("An unmet environmental precondition must retain its reason")
                }
                return Prerequisite(operationID: operation.operationID, reason: reason)
            }
        failures = operationResults
            .filter { $0.liveGateDisposition == .failed }
            .sorted { $0.operationID < $1.operationID }
            .map { operation in
                guard let failureReason = operation.liveGateFailureReason else {
                    preconditionFailure("A failed live-gate operation must retain an observed reason")
                }
                return Failure(
                    operationID: operation.operationID,
                    failureReason: failureReason
                )
            }
    }

    var failed: Int { failures.count }

    var accounted: Int {
        inScopePassed
            + protocolSmoke
            + outOfScope
            + notExercisableWithoutPreconditions.count
            + environmentalPreconditions.count
            + failed
    }

    var classificationLine: String {
        "qualification live gate: in_scope_passed=\(inScopePassed), "
            + "protocol_smoke=\(protocolSmoke), "
            + "out_of_scope=\(outOfScope), "
            + "not_exercisable_without_preconditions=\(notExercisableWithoutPreconditions.count), "
            + "environmental_preconditions=\(environmentalPreconditions.count), "
            + "failed=\(failed) of \(total)"
    }

    var mutatingOperationExclusionLine: String {
        "qualification live gate coverage: mutating operations are not exercised; "
            + "\(mutatingOperationCount) are out of scope for semantic qualification and receive "
            + "only zero-write refusal probes"
    }

    var failureLine: String? {
        guard !failures.isEmpty else { return nil }
        return "failed operations: " + failures.map {
            "\($0.operationID) (failureReason=\($0.failureReason))"
        }.joined(separator: ", ")
    }

    var unmetOperationPreconditionsLine: String? {
        guard !notExercisableWithoutPreconditions.isEmpty else { return nil }
        return "not-exercisable without operation preconditions: "
            + notExercisableWithoutPreconditions.map {
                "\($0.operationID) (reason=\($0.reason))"
            }.joined(separator: ", ")
    }

    var environmentalPreconditionsLine: String? {
        guard !environmentalPreconditions.isEmpty else { return nil }
        return "unmet environmental preconditions: " + environmentalPreconditions.map {
            "\($0.operationID) (reason=\($0.reason))"
        }.joined(separator: ", ")
    }
}

enum QualificationSemanticReadbackValidator {
    static let coreMIDIPortReadbackSource = "host://coremidi/ports"
    static let libraryPanelReadbackSource = "host://accessibility/library-panel"
    /// #1906: offline_read's file tempo compared with Logic's own transport display of the same
    /// (saved) project -- two readers that share no code.
    static let offlineReadTempoReadbackSource = "logic://transport/state#offline_read_file_tempo"

    static func independentReadbackDeferral(
        for operationID: String,
        readbackSource: String? = nil
    ) -> QualificationDeferral? {
        guard let id = OperationID(rawValue: operationID) else { return nil }
        if id == .midiListPorts, readbackSource == coreMIDIPortReadbackSource {
            return nil
        }
        if id == .tracksListLibrary, readbackSource == libraryPanelReadbackSource {
            return nil
        }
        if id == .projectOfflineRead, readbackSource == offlineReadTempoReadbackSource {
            return nil
        }
        return SemanticOracleTable.byOperationID[id]?.independentReadbackDeferral
    }

    static func canUseIndependentReadback(for operationID: OperationID) -> Bool {
        operationID == .midiListPorts || operationID == .tracksListLibrary || operationID == .projectOfflineRead
            || SemanticOracleTable.byOperationID[operationID]?.independentReadbackDeferral == nil
    }

    static func validate(
        operationID: String,
        responseData: Data,
        readbackData: Data,
        readbackSource: String? = nil
    ) -> Bool? {
        switch OperationID(rawValue: operationID) {
        case .systemHealth:
            // Bespoke: full typed-payload equality against the independent read.
            return healthMatches(responseData, readbackData)
        case .projectOfflineRead where readbackSource == offlineReadTempoReadbackSource:
            guard let oracle = SemanticOracleTable.byOperationID[.projectOfflineRead],
                  oracle.evaluate(responseData: responseData, readbackData: readbackData) != false else { return false }
            return offlineReadTempoMatches(responseData, readbackData)
        case .some(let id):
            // Preserve raw response/protocol checks, but do not promote a declared
            // non-independent agreement to semantic readback. Malformed/divergent
            // protocol evidence still fails rather than silently becoming smoke.
            guard let oracle = SemanticOracleTable.byOperationID[id] else { return nil }
            let verdict = oracle.evaluate(responseData: responseData, readbackData: readbackData)
            switch verdict {
            case .some(true) where independentReadbackDeferral(
                for: operationID,
                readbackSource: readbackSource
            ) != nil:
                return nil
            default:
                return verdict
            }
        case .none:
            return nil
        }
    }

    /// The file's constant tempo (offline_read `project.tempo.bpm`) equals the tempo Logic shows
    /// for the open project in `logic://transport/state`, to the editor's 0.01 BPM.
    static func offlineReadTempoMatches(_ responseData: Data, _ readbackData: Data) -> Bool {
        guard let response = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              response["success"] as? Bool == true,
              let project = response["project"] as? [String: Any],
              let tempo = project["tempo"] as? [String: Any],
              let fileBPM = (tempo["bpm"] as? NSNumber)?.doubleValue,
              let readback = try? JSONSerialization.jsonObject(with: readbackData) as? [String: Any],
              readback["unverified"] as? Bool != true,
              let payload = readback["data"] as? [String: Any],
              let state = payload["state"] as? [String: Any],
              let liveBPM = (state["tempo"] as? NSNumber)?.doubleValue else { return false }
        return abs(fileBPM - liveBPM) < 0.01
    }

    private static func healthMatches(_ responseData: Data, _ readbackData: Data) -> Bool {
        guard let response = try? JSONDecoder().decode(HealthResult.self, from: responseData),
              let readback = try? JSONDecoder().decode(HealthResult.self, from: readbackData) else {
            return false
        }
        return response == readback
    }
}

struct QualificationNegativeResult: Equatable, Sendable {
    let toolIsError: Bool
    let state: String
    let error: String
    let writeAttempted: Bool
    let healthBefore: Data
    let healthAfter: Data
    let catalogBefore: Data
    let catalogAfter: Data

    var healthReadStable: Bool { healthBefore == healthAfter }
    var catalogReadStable: Bool { catalogBefore == catalogAfter }

    var isFailClosedAndStable: Bool {
        // Health warms during cache polling and MCU registration; zero-write plus a stable catalog is dispositive.
        toolIsError
            && state == "C"
            && error == "invalid_params"
            && !writeAttempted
            && catalogReadStable
    }
}

struct QualificationDriveResult: Equatable, Sendable {
    let handshake: QualificationHandshake?
    let health: QualificationHealth?
    let catalog: OperationCatalogSnapshot?
    let expectedOperationCount: Int
    let traceList: QualificationTraceList?
    let traceDetail: QualificationTraceDetail?
    let negative: QualificationNegativeResult?
    let observedLocale: String
    let operationResults: [String: QualificationOperationResult]
    let wireFrames: [QualificationWireFrame]
    let mutationRestoreRecords: [QualificationMutationRestoreRecord]
    let failureReason: String?

    init(
        handshake: QualificationHandshake?,
        health: QualificationHealth?,
        catalog: OperationCatalogSnapshot?,
        expectedOperationCount: Int,
        traceList: QualificationTraceList?,
        traceDetail: QualificationTraceDetail? = nil,
        negative: QualificationNegativeResult?,
        observedLocale: String,
        operationResults: [String: QualificationOperationResult] = [:],
        wireFrames: [QualificationWireFrame] = [],
        mutationRestoreRecords: [QualificationMutationRestoreRecord] = [],
        failureReason: String?
    ) {
        self.handshake = handshake
        self.health = health
        self.catalog = catalog
        self.expectedOperationCount = expectedOperationCount
        self.traceList = traceList
        self.traceDetail = traceDetail
        self.negative = negative
        self.observedLocale = observedLocale
        self.operationResults = operationResults
        self.wireFrames = wireFrames
        self.mutationRestoreRecords = mutationRestoreRecords
        self.failureReason = failureReason
    }

    var handshakeOK: Bool { handshake?.isValid == true }
    var healthOK: Bool { health?.isValid == true && health?.identifiesLiveLogic == true }
    var catalogCountMatch: Bool {
        guard let catalog else { return false }
        return catalog.operationCount == expectedOperationCount
            && catalog.operations.count == catalog.operationCount
    }
    var traceOK: Bool {
        guard let traceDetail,
              traceDetail.operationID == OperationID.systemSagaExecute.rawValue,
              traceDetail.phases.first == TracePhase.requestReceived.rawValue,
              traceDetail.phases.last == TracePhase.resultEmitted.rawValue,
              let summary = traceList?.traces.first(where: {
                  $0.traceID == traceDetail.traceID
                      && $0.operationID == traceDetail.operationID
              }) else {
            return false
        }
        return summary.phaseCount > 0 && summary.phaseCount == traceDetail.phases.count
    }
    var negativeFailclosed: Bool { negative?.isFailClosedAndStable == true }
    var allChecksPass: Bool {
        handshakeOK && healthOK && catalogCountMatch && traceOK && negativeFailclosed
    }
    var observedVariant: String {
        guard let identifier = health?.logicProVariant else { return "unknown" }
        return identifier == LogicProVariant.creatorStudio.rawValue
            ? LogicVariant.creatorStudio.rawValue
            : identifier
    }
    var logicProVersion: String { health?.logicProVersion ?? "unknown" }
    var identifiesLiveLogic: Bool { health?.identifiesLiveLogic == true }
    var availabilityObservation: QualificationAvailabilityObservation? {
        health?.availabilityObservation
    }
}

enum QualificationTransportError: Error, Equatable, CustomStringConvertible, Sendable {
    case requestTimeout(phase: String)
    case nonZeroExit(status: Int32, stderr: String)
    case malformedFrame(String)
    case closedPipe(phase: String)
    case launchFailed(String)
    case protocolViolation(String)
    case supportBundleOutcomeQuiesced(String)
    case supportBundleOutcomeUncertain(String)
    /// A failed transport cycle whose recovery could not be confirmed (stopped, the exact
    /// four-component position, and the original display mode, each read back on its own), or any
    /// cycle that attempted a display-mode switch and could not confirm the original mode back
    /// (`withPositionDisplay`). The machine is in a state nobody has read, so the drive stops
    /// mutating.
    case recoveryUnconfirmed(String)
    case shutdownTimeout
    case unimplemented

    var description: String {
        switch self {
        case .requestTimeout(let phase): "qualification_transport_timeout:\(phase)"
        case .nonZeroExit(let status, let stderr):
            "qualification_transport_nonzero_exit:\(status):\(stderr)"
        case .malformedFrame(let detail): "qualification_transport_malformed_frame:\(detail)"
        case .closedPipe(let phase): "qualification_transport_closed_pipe:\(phase)"
        case .launchFailed(let detail): "qualification_transport_launch_failed:\(detail)"
        case .protocolViolation(let detail): "qualification_transport_protocol_violation:\(detail)"
        case .supportBundleOutcomeQuiesced(let detail):
            "qualification_support_bundle_outcome_quiesced:\(detail)"
        case .supportBundleOutcomeUncertain(let detail):
            "qualification_support_bundle_outcome_uncertain:\(detail)"
        case .recoveryUnconfirmed(let detail):
            "qualification_transport_recovery_unconfirmed:\(detail)"
        case .shutdownTimeout: "qualification_transport_shutdown_timeout"
        case .unimplemented: "qualification_transport_unimplemented"
        }
    }

    var requiresDriveAbort: Bool {
        switch self {
        case .supportBundleOutcomeQuiesced, .supportBundleOutcomeUncertain, .recoveryUnconfirmed: true
        default: false
        }
    }
}

struct QualificationPluginReadRefreshReceipt: Equatable, Sendable {
    let source: String
    let refreshed: Bool
    let changedSections: Set<String>

    var provesFreshTracks: Bool {
        source == "ax_fallback_poller" && refreshed && changedSections.contains("tracks")
    }
}

struct QualificationTransport: Sendable {
    let handshakeTimeout: TimeInterval
    let requestTimeout: TimeInterval
    let shutdownGrace: TimeInterval
    let midiPortReadback: @Sendable () throws -> Data
    let libraryPanelReadback: @Sendable () throws -> Data
    let cleanupSleep: @Sendable (TimeInterval) -> Void
    let supportBundleRoot: @Sendable () -> URL
    let supportBundleQuiescer: @Sendable (
        QualificationSubprocessSession
    ) throws -> QualificationSubprocessSession.ShutdownOutcome
    let supportBundleRemover: @Sendable (URL, SecureFD.Identity) throws -> String
    /// Reads Logic's UI (window server + AX, read-only) once before and once after every
    /// operation. Required: a transport cannot be built without one, so no driven operation skips
    /// the UI invariants. Live drives pass `QualificationUIInvariants.observeLogic`. An observer
    /// that answers nil fails the operation, so an unavailable observation is never a clean one.
    let uiObserver: @Sendable () -> QualificationUIObservation?
    let uiSettleSleep: @Sendable (TimeInterval) -> Void
    /// When set, `drive` reads the starting state before the first operation and refuses to start
    /// unless it is the canonical one (`QualificationStartingState`): main window frontmost, the
    /// keyboard on the track group, exactly one selected track, a stopped transport, and no menu,
    /// modal, editor or Marker List. The live gate always sets it; a transport built without it
    /// (a unit test of the transport itself) checks nothing about the machine it runs on.
    let startingWindowFacts: (@Sendable () -> QualificationStartingWindowFacts)?
    /// When set, the marker-navigation and bar restore cycles run with the control bar in Beats
    /// mode and give the original mode back (`withBeatsPositionDisplay`); the transport cycles hold
    /// Beats only for their exact position reads and send their requests in the original mode
    /// (`withPositionDisplay`). The live drive always sets it; a transport built without it leaves
    /// Logic's display alone.
    let positionDisplay: QualificationPositionDisplay?
    /// Puts the keyboard back on the arrange view's track group after a recipe reopened the
    /// fixture document (a reopened project's window takes focus on its track contents, not on
    /// the track group the run started from). Answers nil once it is there, else why not. The
    /// live drive always sets it; without it a reopening recipe cannot restore focus and fails.
    let trackGroupFocuser: (@Sendable () -> String?)?

    init(
        uiObserver: @escaping @Sendable () -> QualificationUIObservation?,
        startingWindowFacts: (@Sendable () -> QualificationStartingWindowFacts)? = nil,
        positionDisplay: QualificationPositionDisplay? = nil,
        trackGroupFocuser: (@Sendable () -> String?)? = nil,
        handshakeTimeout: TimeInterval = 45,
        requestTimeout: TimeInterval = 10,
        shutdownGrace: TimeInterval = 1,
        midiPortReadback: @escaping @Sendable () throws -> Data = {
            try QualificationTransport.coreMIDIPortReadback()
        },
        libraryPanelReadback: @escaping @Sendable () throws -> Data = {
            try QualificationLibraryPanelReader.read()
        },
        cleanupSleep: @escaping @Sendable (TimeInterval) -> Void = {
            Thread.sleep(forTimeInterval: $0)
        },
        supportBundleRoot: @escaping @Sendable () -> URL = {
            SystemDispatcher.supportBundleRoot
        },
        supportBundleQuiescer: @escaping @Sendable (
            QualificationSubprocessSession
        ) throws -> QualificationSubprocessSession.ShutdownOutcome = {
            try $0.shutdown()
        },
        supportBundleRemover: @escaping @Sendable (URL, SecureFD.Identity) throws -> String = {
            try QualificationTransport.removeOwnedSupportBundle(at: $0, expectedIdentity: $1)
        },
        uiSettleSleep: @escaping @Sendable (TimeInterval) -> Void = {
            Thread.sleep(forTimeInterval: $0)
        }
    ) {
        self.handshakeTimeout = handshakeTimeout
        self.requestTimeout = requestTimeout
        self.shutdownGrace = shutdownGrace
        self.midiPortReadback = midiPortReadback
        self.libraryPanelReadback = libraryPanelReadback
        self.cleanupSleep = cleanupSleep
        self.supportBundleRoot = supportBundleRoot
        self.supportBundleQuiescer = supportBundleQuiescer
        self.supportBundleRemover = supportBundleRemover
        self.uiObserver = uiObserver
        self.uiSettleSleep = uiSettleSleep
        self.startingWindowFacts = startingWindowFacts
        self.positionDisplay = positionDisplay
        self.trackGroupFocuser = trackGroupFocuser
    }

    /// Environment the same-artifact qualification drives the server with.
    ///
    /// #394: ADR-002 target_ref ships DEFAULT ON — the server reads an ABSENT
    /// `LOGIC_MCP_ADR002_TARGET_REF` as ON (`!= "0"`). Qualification therefore
    /// attests the SHIPPED DEFAULT by leaving the variable ABSENT (even if the
    /// base inherited a pin), exactly what a default deployment runs — rather
    /// than pinning the `=0` kill-switch, which diverged from the shipped
    /// default. The session-random target/trace IDs this surfaces are
    /// ID-normalized by `QualificationTranscriptNormalizer` before the transcript
    /// is emitted (cross-run ID stability). The `=0` kill-switch is the operator
    /// rollback config — it is NOT run as a secondary same-artifact qualification
    /// drive; it is exercised only by a FeatureFlags env-contract UNIT test (via
    /// `adr002KillSwitchEnvironment`, alongside the absent / `=0` / `=1` cases in
    /// `FeatureFlagEnvironmentTests`).
    ///
    /// ADR-003 strict params and ADR-005 tracing are pinned to their shipped
    /// default ("1" reads identically to the default-ON `!= "0"`), so
    /// qualification and production agree on those too.
    static func qualificationEnvironment(base: [String: String]) -> [String: String] {
        var environment = base
        environment.removeValue(forKey: "LOGIC_MCP_ADR002_TARGET_REF")
        environment["LOGIC_MCP_ADR003_STRICT_PARAMS"] = "1"
        environment["LOGIC_MCP_ADR005_OPERATION_TRACE"] = "1"
        return environment
    }

    /// The `=0` kill-switch environment — the operator's documented ADR-002
    /// rollback. Consumed by a FeatureFlags env-contract UNIT test, NOT by a
    /// secondary same-artifact qualification drive, so the rollback config stays
    /// exercised now that the PRIMARY qualification attests the shipped default
    /// (absent = ON) instead of this config.
    static func adr002KillSwitchEnvironment(base: [String: String]) -> [String: String] {
        var environment = qualificationEnvironment(base: base)
        environment["LOGIC_MCP_ADR002_TARGET_REF"] = "0"
        return environment
    }

    static func qualificationLocaleIdentifier(_ identifier: String) -> String {
        switch Locale(identifier: identifier).language.languageCode?.identifier.lowercased() {
        case "en": QualificationLocale.enUS.rawValue
        case "ko": QualificationLocale.koKR.rawValue
        default: identifier.replacingOccurrences(of: "_", with: "-")
        }
    }

    func drive(_ request: QualificationDriveRequest) throws -> QualificationDriveResult {
        // #399 (CEO audit P0) — the fault-injection probe timeout only applies in
        // debug, where the seam exists. A release build has no
        // `QualificationFaultInjection`, so `faultActive` is a constant false and
        // the probe uses its normal request timeout.
        #if FAULT_TEST_SEAM
        let faultActive = QualificationFaultInjection(environment: request.environment) != nil
        #else
        let faultActive = false
        #endif
        let session = QualificationSubprocessSession(
            request: request,
            requestTimeout: requestTimeout,
            shutdownGrace: shutdownGrace
        )
        try session.start()

        do {
            let handshake = try initialize(session)
            // The UI locale comes from a MENU-BAR read (`AXLogicProElements+Menu.swift:25`): the
            // observed top-level titles must contain one language's full set. That read is
            // TRANSIENTLY EMPTY -- measured, three consecutive fresh processes reported `unknown`
            // and two reads seconds later reported `en-US`, with Logic untouched between them.
            //
            // Sampling it once meant a single unreadable read aborted the entire run, and the guard
            // downstream reported it as a locale MISMATCH for a locale that was correct. That
            // message cost eight wrong explanations before the mechanism was found.
            //
            // Retried ONLY while the value is unrecognised. A recognised locale -- en-US or ko-KR --
            // stops immediately even when it is the WRONG one, because that is a real mismatch and
            // must still fail closed. Retrying an unrecognised value cannot convert a genuine
            // ko-KR run into an en-US pass: ko-KR is recognised and exits the loop on the first read.
            var healthBefore = try health(session, id: 2, phase: "health_before")
            var localeRetryID = 900
            while QualificationLocale(rawValue: healthBefore.value.logicProUILocale) == nil,
                  localeRetryID < 906 {
                Thread.sleep(forTimeInterval: 1.5)
                healthBefore = try health(session, id: localeRetryID, phase: "health_before_retry")
                localeRetryID += 1
            }
            let catalogBefore = try catalog(session, id: 3, phase: "catalog_before")
            let baselineTraceList = try traces(session, id: 4)
            let baselineTraceIDs = Set(baselineTraceList.traces.map(\.traceID))
            let traceSeedBody = try traceSeed(session, id: 5)
            let traceList = try traces(session, id: 6)
            let seededTraces = traceList.traces.filter {
                !baselineTraceIDs.contains($0.traceID)
                    && $0.operationID == OperationID.systemSagaExecute.rawValue
                    && $0.phaseCount > 0
                    && TraceID.isValid($0.traceID)
            }
            guard seededTraces.count == 1, let traceSummary = seededTraces.first else {
                throw QualificationTransportError.protocolViolation(
                    "trace_roundtrip: expected one new traced operation with events"
                )
            }
            let traceDetail = try trace(session, id: 7, traceID: traceSummary.traceID)
            guard traceDetail.traceID == traceSummary.traceID,
                  traceDetail.operationID == traceSummary.operationID,
                  traceDetail.phases.first == TracePhase.requestReceived.rawValue,
                  traceDetail.phases.last == TracePhase.resultEmitted.rawValue else {
                throw QualificationTransportError.protocolViolation(
                    "trace_roundtrip: trace identity or events mismatch"
                )
            }
            let negativeBody = try negative(session, id: 8)
            // #373 Phase A: seed a saga JOURNAL record so `system.saga_status` has something to
            // report. Exactly the shape `traceSeed` above already establishes -- the transport
            // arranges the state a read-only probe needs, then probes it. Nothing new is being
            // decided here; `probeParams` has handed `systemGetTrace` a seeded `trace_id` since
            // this file was written.
            //
            // The seed is a REFUSED saga (`feature_disabled`), so no step ever executes and nothing
            // is mutated -- but the journal still records the outcome, which is what
            // `saga_status` reads. A zero-write seed.
            _ = try? sagaSeed(session, id: 9)
            var nextID = 10
            // The trace id the next `system.get_trace` probe should ask for. It starts as the one
            // the round-trip above proved, and is replaced whenever a reader re-seeds.
            var seededTraceID = traceSummary.traceID
            // #373 Phase B: the verified write-and-restore cycles this run produced. Empty until a
            // recipe exists for an operation, which is the honest shape — the artifact has always
            // been emitted and has always been empty.
            var mutationRestoreRecords: [QualificationMutationRestoreRecord] = []
            var operationResults: [String: QualificationOperationResult] = [:]
            var preparedReadParams: [OperationID: [String: Any]] = [:]
            var readProbePreparationFailures: [OperationID: String] = [:]
            let requestedIDs = Set(request.operations.map(\.id))
            let requestedTransportOperations = Set(Self.transportExpectedPlaying.keys)
                .intersection(requestedIDs)
            let wholeRunTransportSpec = request.operations.first {
                requestedTransportOperations.contains($0.id)
            }
            var wholeRunTransportBaseline: (motion: TransportMotion, raw: String)?
            var wholeRunTransportFailure: String?
            if !requestedTransportOperations.isEmpty {
                do {
                    wholeRunTransportBaseline = try observedTransportMotion(
                        session,
                        nextID: &nextID,
                        phase: "transport_run.pre_state"
                    )
                } catch {
                    wholeRunTransportFailure = "whole-run transport baseline unreadable: "
                        + Self.observedFailureReason(from: error, during: "transport_run.pre_state")
                        + "; residual unverified"
                }
            }
            let requestedMixerReads = Self.mixerReadProbeOperationIDs.intersection(requestedIDs)
            let requestedPluginReads = Self.pluginReadProbeOperationIDs.intersection(requestedIDs)
            let pluginReadRefresh: () throws
                -> (receipt: QualificationPluginReadRefreshReceipt?, isError: Bool) = {
                let refreshID = nextID
                nextID += 1
                return try pluginReadBoundaryRefresh(
                    session,
                    id: refreshID,
                    timeout: try Self.readProbeRefreshTimeout()
                )
            }
            let pluginReadPreparation: () throws -> [OperationID: [String: Any]] = {
                try Self.preparePluginReadProbeParams(
                    tracksRead: {
                        let tracksReadID = nextID
                        nextID += 1
                        return try resourceReadback(
                            session, id: tracksReadID, uri: "logic://tracks",
                            phase: "plugin_read_probe_tracks")
                    },
                    inventoryRead: { track in
                        let inventoryID = nextID
                        nextID += 1
                        return try pluginInventory(
                            session, id: inventoryID, track: track,
                            phase: "plugin_read_probe_inventory.\(track)"
                        )
                    }
                )
            }
            let readPreparation = Self.prepareRequestedReadProbeParams(
                requestedMixerReads: requestedMixerReads,
                requestedPluginReads: requestedPluginReads,
                refresh: { timeout in
                    let refreshID = nextID
                    nextID += 1
                    return try invoke(
                        session, id: refreshID, tool: "logic_system", command: "refresh_cache",
                        params: [:], phase: "read_probe_refresh", timeout: timeout)
                },
                pluginPreparation: pluginReadPreparation
            )
            preparedReadParams.merge(readPreparation.params) { current, _ in current }
            readProbePreparationFailures.merge(readPreparation.failures) { current, _ in current }
            if let startingWindowFacts {
                try requireCanonicalStartingState(
                    session, nextID: &nextID, windowFacts: startingWindowFacts)
            }
            for spec in request.operations {
                // The UI as this operation found it. Read before anything is sent.
                let uiBefore = QualificationUIInvariants.settledBaseline(observe: uiObserver, sleep: uiSettleSleep)
                var response: (text: String, isError: Bool)?
                var responseRequestID: String?
                var responseFailure: String? = readProbePreparationFailures[spec.id]
                var liveFixturePrecondition: QualificationLiveFixturePrecondition?
                var phaseBRecord: QualificationMutationRestoreRecord?
                var phaseBRefusal: String?
                // `tracks.rename` reuses the negative probe's response below and never reaches the
                // normal dispatch, so its recipe runs HERE rather than inside that branch. Putting
                // it with the others cost a run to find out: the recipe was written, compiled, and
                // silently never fired.
                if spec.id == .tracksRename {
                    do {
                        let cycle = try trackStringRestoreCycle(
                            session, startingAt: nextID, spec: spec, readbackField: "name")
                        mutationRestoreRecords.append(cycle.record)
                        phaseBRecord = cycle.record
                        nextID = cycle.nextID
                    } catch {
                        phaseBRefusal = Self.observedFailureReason(
                            from: error, during: "phase_b recipe")
                        nextID += 20
                    }
                }
                do {
                    if spec.id == .systemSagaExecute {
                        responseRequestID = "5"
                        response = (traceSeedBody.text, traceSeedBody.toolIsError)
                    } else if spec.id == .tracksRename {
                        responseRequestID = "8"
                        response = (negativeBody.text, negativeBody.toolIsError)
                    } else {
                        // #373 Phase A: RE-SEED the trace store immediately before the two
                        // operations that read it.
                        //
                        // The sweep does not run in registry-declaration order — measured
                        // 2026-09-14, it probed `system.clear_traces` (readback-145) BEFORE
                        // `system.get_trace` (149) and `system.list_recent_traces` (155), so the
                        // clear wiped the store and both readers then read an empty one:
                        // `{"traces":[]}` and `element_not_found: No operation trace exists for the
                        // requested trace_id`. Both came back `not_qualified`, and the cause was
                        // the recipe's ordering rather than anything about the operations.
                        //
                        // Fixing the ORDER would work until the order changes again. Seeding here
                        // makes each reader arrange the state it needs, which is the pattern the
                        // trace seed above already establishes and is indifferent to sweep order.
                        // The seed is a REFUSED `saga_execute` — a typed zero-write refusal — so it
                        // records a trace without mutating anything.
                        // `tracks.list_library` is deliberately not seeded with a library scan.
                        // Its qualification readback comes from the separate read-only host AX
                        // panel census, not from the product cache or a scan that changes state.
                        // #373 Phase B: operations with a write-and-restore recipe run it here.
                        // A refusal inside the cycle is NOT swallowed into a pass — the record is
                        // simply absent and the operation falls through to the existing zero-write
                        // deferral, which is what "no evidence" should look like.
                        if spec.id == .transportSetTempo {
                            do {
                                let cycle = try tempoRestoreCycle(
                                    session, startingAt: nextID, spec: spec)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 14
                            }
                        }
                        if spec.id == .projectOfflineEdit {
                            do {
                                let cycle = try offlineEditRestoreCycle(
                                    session, startingAt: nextID, spec: spec)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 40
                            }
                        }
                        // Two operations move the playhead by bar number and read it back out of
                        // the same transport resource: `navigate.goto_bar` and
                        // `transport.goto_position`. `goto_position` also accepts a `position`
                        // string, and the cycle deliberately drives the `bar` form — that is the
                        // shape both share, so one machine covers both without the recipe having to
                        // know which dispatcher it landed in.
                        if Self.playheadRestoreOperations.contains(spec.id) {
                            let cleanupWitness = PhaseCCleanupWitness()
                            do {
                                let cycle = try withBeatsPositionDisplay(session, nextID: &nextID) {
                                    try playheadRestoreCycle(
                                        session, startingAt: $0, spec: spec, cleanup: cleanupWitness)
                                }
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                try Self.abortIfDisplayModeHeld(session, cleanup: cleanupWitness)
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                    + "; cleanup: " + cleanupWitness.summary
                                nextID += 14
                            }
                        }
                        if spec.id == .systemExportSupportBundle {
                            do {
                                let cycle = try supportBundleArtifactRestoreCycle(
                                    session, startingAt: nextID, spec: spec)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch let error as QualificationTransportError
                                where error.requiresDriveAbort {
                                throw error
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                // The recipe sends one MCP request. Reserve a few IDs on refusal
                                // so a future extra deciding read cannot collide with the sweep.
                                nextID += 4
                            }
                        }
                        if let direction = Self.playheadStepDirections[spec.id] {
                            do {
                                let cycle = try playheadStepRestoreCycle(
                                    session, startingAt: nextID, spec: spec, direction: direction)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(from: error, during: "phase_b recipe")
                                nextID += 24
                            }
                        }
                        if let field = Self.parameterlessToggleField[spec.id] {
                            do {
                                let cycle = try parameterlessToggleRestoreCycle(
                                    session, startingAt: nextID, spec: spec, readbackField: field)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 12
                            }
                        }
                        if Self.phaseCTrackCyclesEnabled, spec.id == .tracksDelete {
                            do {
                                let cycle = try trackStagedDeleteCycle(
                                    session, startingAt: nextID, spec: spec)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_c recipe")
                                nextID += 60
                            }
                        }
                        if Self.phaseCTrackCyclesEnabled,
                           Self.trackCreateRestoreOperations.contains(spec.id) {
                            let cleanupWitness = PhaseCCleanupWitness()
                            do {
                                let cycle = try trackCreateRestoreCycle(
                                    session, startingAt: nextID, spec: spec, cleanup: cleanupWitness)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_c recipe")
                                    + "; cleanup: " + cleanupWitness.summary
                                nextID += 40
                            }
                        }
                        if let direction = Self.historyRestoreDirection[spec.id] {
                            do {
                                let cycle = try historyRestoreCycle(
                                    session, startingAt: nextID, spec: spec, direction: direction)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 40
                            }
                        }
                        // The marker cycles report what their cleanup did on a refusal: a probe
                        // the cleanup could not identify on a fresh read is left, and named.
                        if spec.id == .navigateGotoMarker {
                            let cleanupWitness = PhaseCCleanupWitness()
                            do {
                                let cycle = try withBeatsPositionDisplay(session, nextID: &nextID) {
                                    try markerNavigationRestoreCycle(
                                        session, startingAt: $0, spec: spec, cleanup: cleanupWitness)
                                }
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                try Self.abortIfDisplayModeHeld(session, cleanup: cleanupWitness)
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                    + "; cleanup: " + cleanupWitness.summary
                                nextID += 60
                            }
                        }
                        if let mode = Self.markerStagedRestoreMode[spec.id] {
                            let cleanupWitness = PhaseCCleanupWitness()
                            do {
                                let cycle = try markerStagedRestoreCycle(
                                    session, startingAt: nextID, spec: spec, mode: mode,
                                    cleanup: cleanupWitness)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                    + "; cleanup: " + cleanupWitness.summary
                                nextID += 60
                            }
                        }
                        if spec.id == .navigateCreateMarker {
                            let cleanupWitness = PhaseCCleanupWitness()
                            do {
                                let cycle = try markerCreateRestoreCycle(
                                    session, startingAt: nextID, spec: spec, cleanup: cleanupWitness)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                    + "; cleanup: " + cleanupWitness.summary
                                nextID += 40
                            }
                        }
                        if let expected = Self.transportExpectedPlaying[spec.id] {
                            let recoveryWitness = TransportRecoveryWitness()
                            do {
                                let cycle = try withPositionDisplay(
                                    session, nextID: &nextID, requiresStationaryStart: true,
                                    recovery: recoveryWitness
                                ) { id, beats in
                                    try transportRestoreCycle(
                                        session, startingAt: id, spec: spec,
                                        expectedPlaying: expected, beats: beats,
                                        recovery: positionDisplay == nil ? nil : recoveryWitness)
                                }
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch let error as QualificationTransportError
                                where error.requiresDriveAbort {
                                // Playback, the playhead or the display mode is in a state nobody
                                // has read back: nothing further is written.
                                throw error
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 32
                            }
                        }
                        if spec.id == .tracksSelect {
                            do {
                                let cycle = try selectionRestoreCycle(
                                    session, startingAt: nextID, spec: spec)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 14
                            }
                        }
                        if let field = Self.valueRestoreReadbackField[spec.id] {
                            do {
                                let cycle = try valueRestoreCycle(
                                    session, startingAt: nextID, spec: spec, readbackField: field)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 12
                            }
                        }
                        if let field = Self.booleanToggleReadbackField[spec.id] {
                            do {
                                let cycle = try booleanToggleRestoreCycle(
                                    session, startingAt: nextID, spec: spec, readbackField: field)
                                mutationRestoreRecords.append(cycle.record)
                                phaseBRecord = cycle.record
                                nextID = cycle.nextID
                            } catch {
                                // A recipe that ran and REFUSED is not the same fact as no recipe,
                                // and the old `try?` made them identical — both arrived as the
                                // generic "live mutation requires an operation-specific recipe".
                                // Measured 2026-09-14: `tracks.arm` answers State B with
                                // `verified:false` and `logic://tracks` shows `isArmed` unmoved, so
                                // the cycle refused for a reason worth reading. Carrying it turns a
                                // silent skip into a diagnosis.
                                phaseBRefusal = Self.observedFailureReason(
                                    from: error, during: "phase_b recipe")
                                nextID += 12
                            }
                        }
                        if spec.id == .systemGetTrace || spec.id == .systemListRecentTraces {
                            let seedID = nextID
                            nextID += 1
                            _ = try? traceSeed(session, id: seedID)
                            // Read the id back rather than take it from the seed's own envelope.
                            // The refusal `saga_execute` emits carries no `trace_id`, so trusting
                            // its body left `seededTraceID` holding the pre-sweep value that
                            // `clear_traces` had already wiped — `get_trace` then asked for a trace
                            // that no longer existed and was refused, which is the same failure
                            // wearing a different cause. The listing is the authority on what the
                            // store currently holds.
                            let listID = nextID
                            nextID += 1
                            if let listed = try? traces(session, id: listID),
                               let newest = listed.traces.first {
                                seededTraceID = newest.traceID
                            }
                        }
                        var seededSessionSnapshotID: String?
                        if let purpose = Self.sessionInspectionSeedPurpose(for: spec.id) {
                            let seedID = nextID
                            // Reserve the optional fresh-read retry's ID even when the first
                            // seed succeeds. No retry may collide with the planner probe.
                            nextID += 2
                            // A failed seed sends no handle, so the planner's refusal is recorded
                            // as the failure it is rather than skipped.
                            seededSessionSnapshotID = try? sessionInspectionSeed(
                                session, startingAt: seedID, purpose: purpose)
                        }
                        if responseFailure == nil, spec.id == .projectOfflineRead {
                            // #1906: read the fixture's own saved file, then compare it with the
                            // tempo Logic shows for the same project (the readback below).
                            preparedReadParams.removeValue(forKey: spec.id)
                            let projectID = nextID
                            nextID += 1
                            if let path = try? fixtureProjectFilePath(
                                session, id: projectID, phase: "offline_read_probe.project") {
                                preparedReadParams[spec.id] = ["path": path]
                            } else {
                                // A path that cannot exist: the read runs and refuses with
                                // element_not_found, classified below as the unmet precondition.
                                preparedReadParams[spec.id] = ["path": Self.offlineReadUnsavedFixtureProbePath]
                                liveFixturePrecondition = .savedFixtureProject
                            }
                        }
                        if responseFailure == nil, requestedMixerReads.contains(spec.id) {
                            let mixerInspectionID = nextID
                            // Request a single passive census. Never retry a refusal that
                            // could have omitted UI effects from its report.
                            nextID += 1
                            do {
                                let inspection = try sessionInspectionSeedPayload(
                                    session, startingAt: mixerInspectionID, purpose: .mixerRead)
                                guard let admissible = Self.validatedMixerReadProbeParams(
                                    from: inspection.responseData
                                ) else {
                                    throw QualificationTransportError.protocolViolation(
                                        "mixer_read_probe_inspection: response was not a current request-owned read-only strip census"
                                    )
                                }
                                let current = admissible.filter {
                                    requestedMixerReads.contains($0.key)
                                }
                                for requestedID in requestedMixerReads {
                                    preparedReadParams.removeValue(forKey: requestedID)
                                }
                                preparedReadParams.merge(current) { _, fresh in fresh }
                                if preparedReadParams[spec.id] == nil {
                                    liveFixturePrecondition = switch spec.id {
                                    case .mixerGetOutputVerified: .mixerOutputTarget
                                    case .mixerGetInputBusVerified: .mixerInputBusTarget
                                    case .mixerGetSendDestinationVerified, .mixerGetSendBypassVerified:
                                        .mixerOccupiedSend
                                    default: nil
                                    }
                                }
                            } catch {
                                preparedReadParams.removeValue(forKey: spec.id)
                                responseFailure = Self.observedFailureReason(
                                    from: error, during: "fresh mixer read-probe inspection")
                            }
                        }
                        if responseFailure == nil, requestedPluginReads.contains(spec.id) {
                            responseFailure = Self.refreshPluginReadProbeParams(
                                for: spec.id,
                                preparedReadParams: &preparedReadParams,
                                refresh: pluginReadRefresh,
                                pluginPreparation: pluginReadPreparation
                            )
                            if responseFailure == nil, preparedReadParams[spec.id] == nil {
                                liveFixturePrecondition = switch spec.id {
                                case .pluginsGetHostParameterManifest: .pluginHostManifestTarget
                                case .pluginsGetParamVerified: .pluginReadableParameter
                                case .pluginsGetChannelEQStateVerified: .pluginChannelEQ
                                case .pluginsPlanParameterChanges: .pluginPlannableParameter
                                default: nil
                                }
                            }
                        }
                        let responseID = nextID
                        nextID += 1
                        responseRequestID = String(responseID)
                        let probeTimeout: TimeInterval? = faultActive && spec.id == .transportPlay
                            ? spec.deadline.seconds + 5
                            : nil
                        response = try operation(
                            session,
                            id: responseID,
                            spec: spec,
                            traceID: seededTraceID,
                            sessionSnapshotID: seededSessionSnapshotID,
                            preparedReadParams: preparedReadParams,
                            timeout: probeTimeout
                        )
                    }
                } catch let error as QualificationTransportError
                    where error.requiresDriveAbort {
                    throw error
                } catch {
                    responseFailure = responseFailure ?? Self.observedFailureReason(
                        from: error,
                        during: "operation request"
                    )
                }
                if responseFailure == nil,
                   requestedPluginReads.contains(spec.id),
                   let response {
                    responseFailure = Self.pluginReadProbeCleanupFailure(
                        responseData: Data(response.text.utf8)
                    )
                }
                var readbackSource = Self.readbackSource(for: spec)
                var readbackRequestID: String?
                var readbackData: Data?
                var readbackFailure: String?
                do {
                    if spec.id == .systemExportSupportBundle, let phaseBRecord {
                        // The recipe already read the exact verifier-owned directory through
                        // no-follow descriptors and verified every published digest. Re-reading
                        // `logic://system/health` says nothing about that artifact and, because it
                        // is not an AX state resource, cannot satisfy this operation's freshness
                        // contract. Bind the operation result to the independent host observation
                        // that actually decided the cycle instead.
                        readbackSource = QualificationReadbackFreshness
                            .ownedSupportBundleReadbackSource
                        readbackRequestID = "operation-readback-\(nextID)"
                        nextID += 1
                        readbackData = Data(phaseBRecord.readback.utf8)
                    } else if spec.id == .midiListPorts {
                        // The resource endpoint dispatches the same server handler as the tool,
                        // so equality there is circular. Enumerate CoreMIDI from this separate
                        // qualification process while the candidate is alive instead.
                        readbackRequestID = "operation-readback-\(nextID)"
                        nextID += 1
                        readbackData = try midiPortReadback()
                    } else if spec.id == .projectOfflineRead, liveFixturePrecondition == nil {
                        readbackSource = QualificationSemanticReadbackValidator.offlineReadTempoReadbackSource
                        let read = try observedTransportPosition(
                            session, id: nextID, phase: "operation_readback.project.offline_read")
                        readbackRequestID = "operation-readback-\(nextID + 1)"
                        nextID += read.spent
                        readbackData = Data(read.raw.utf8)
                    } else if spec.id == .tracksListLibrary {
                        // The cache resource does not independently establish the visible panel.
                        // Read the exact Library browser from this qualification process instead.
                        readbackRequestID = "operation-readback-\(nextID)"
                        nextID += 1
                        readbackData = try libraryPanelReadback()
                    } else {
                        readbackData = try Self.independentResourceReadback(
                            source: readbackSource,
                            nextRequestID: &nextID,
                            refresh: { refreshID, timeout in
                                return try invoke(
                                    session,
                                    id: refreshID,
                                    tool: "logic_system",
                                    command: "refresh_cache",
                                    params: [:],
                                    phase: "independent_readback_refresh.\(spec.id.rawValue)",
                                    timeout: timeout
                                )
                            },
                            read: { readID in
                                let phase = "operation-readback-\(readID)"
                                readbackRequestID = phase
                                return try resourceReadback(
                                    session,
                                    id: readID,
                                    uri: readbackSource,
                                    phase: phase
                                )
                            }
                        )
                    }
                } catch {
                    readbackFailure = Self.observedFailureReason(
                        from: error,
                        during: "independent readback"
                    )
                }
                let typed = response.flatMap {
                    try? Self.decodeInner(
                        $0.text,
                        phase: "operation_probe.\(spec.id.rawValue)"
                    ) as OperationProbeResult
                }
                let transportRecipeFailure = Self.transportExpectedPlaying[spec.id] == nil
                    ? nil
                    : phaseBRefusal
                // Every operation, after its readback. The reason is JOINED with the
                // existing one rather than replacing it, so a UI violation cannot hide behind an
                // earlier reason and an earlier reason cannot hide it.
                let uiViolation: String? = {
                    guard let uiBefore else {
                        return "ui_invariant: \(spec.id.rawValue): baseline observation unavailable"
                    }
                    // A recipe that closes and reopens the fixture (verified as the same file)
                    // gives back the same document in a new window, so windows and focus are
                    // compared by what they show, not by window-server number or AX element.
                    let identity: QualificationUIInvariants.WindowIdentity =
                        Self.documentReopeningOperations.contains(spec.id) && phaseBRecord != nil
                        ? .document : .windowServer
                    let found = QualificationUIInvariants.settledViolations(
                        before: uiBefore, observe: uiObserver, sleep: uiSettleSleep, identity: identity)
                    return found.isEmpty
                        ? nil
                        : "\(spec.id.rawValue): " + found.joined(separator: "; ")
                }()
                let combinedFailure = [
                    responseFailure ?? readbackFailure ?? transportRecipeFailure, uiViolation,
                ].compactMap { $0 }.joined(separator: " | ")
                operationResults[spec.id.rawValue] = QualificationOperationResult(
                    operationID: spec.id.rawValue,
                    tool: spec.tool.rawValue,
                    command: spec.command,
                    mutability: spec.mutability,
                    requestID: responseRequestID,
                    responseData: response.map { Data($0.text.utf8) },
                    isError: response?.isError,
                    state: typed?.state,
                    error: typed?.error,
                    hint: typed?.hint,
                    reason: typed?.reason,
                    writeAttempted: typed?.writeAttempted,
                    rowSelectionWriteAttempted: typed?.rowSelectionWriteAttempted,
                    rowSelectionRestored: typed?.rowSelectionRestored,
                    readbackSource: readbackSource,
                    readbackRequestID: readbackRequestID,
                    readbackData: readbackData,
                    verification: spec.verification,
                    deadline: spec.deadline,
                    failureReason: combinedFailure.isEmpty ? nil : combinedFailure,
                    liveFixturePrecondition: liveFixturePrecondition,
                    mutationRestore: phaseBRecord,
                    mutationRestoreRefusal: phaseBRefusal
                )
            }
            if !requestedTransportOperations.isEmpty,
               wholeRunTransportFailure == nil,
               let baseline = wholeRunTransportBaseline,
               let transportSpec = wholeRunTransportSpec {
                do {
                    let final = try observedTransportMotion(
                        session,
                        nextID: &nextID,
                        phase: "transport_run.final_state"
                    )
                    if final.motion != baseline.motion {
                        let compensation = compensateTransportMotion(
                            session,
                            spec: transportSpec,
                            target: baseline.motion,
                            nextID: &nextID,
                            phase: "transport_run.cleanup"
                        )
                        wholeRunTransportFailure = "whole-run transport baseline changed from "
                            + "\(baseline.motion) to \(final.motion); compensating restore: "
                            + compensation.summary
                    }
                } catch {
                    let compensation = compensateTransportMotion(
                        session,
                        spec: transportSpec,
                        target: baseline.motion,
                        nextID: &nextID,
                        phase: "transport_run.cleanup"
                    )
                    wholeRunTransportFailure = "whole-run transport final state unreadable: "
                        + Self.observedFailureReason(from: error, during: "transport_run.final_state")
                        + "; compensating restore: " + compensation.summary
                }
            }
            if let wholeRunTransportFailure {
                for operation in requestedTransportOperations {
                    guard let existing = operationResults[operation.rawValue] else { continue }
                    operationResults[operation.rawValue] = Self.appendingFailure(
                        wholeRunTransportFailure,
                        to: existing
                    )
                }
            }
            let healthAfter = try health(session, id: nextID, phase: "health_after")
            nextID += 1
            let catalogAfter = try catalog(session, id: nextID, phase: "catalog_after")
            let negative = QualificationNegativeResult(
                toolIsError: negativeBody.toolIsError,
                state: negativeBody.body.state,
                error: negativeBody.body.error,
                writeAttempted: negativeBody.body.writeAttempted,
                healthBefore: healthBefore.stableData,
                healthAfter: healthAfter.stableData,
                catalogBefore: catalogBefore.stableData,
                catalogAfter: catalogAfter.stableData
            )
            let outcome = try session.shutdown()
            guard !outcome.forced else {
                throw QualificationTransportError.shutdownTimeout
            }
            guard outcome.status == 0 else {
                throw QualificationTransportError.nonZeroExit(
                    status: outcome.status,
                    stderr: session.stderrTail
                )
            }
            return QualificationDriveResult(
                handshake: handshake,
                health: healthBefore.value,
                catalog: catalogBefore.value,
                expectedOperationCount: request.expectedOperationCount,
                traceList: traceList,
                traceDetail: traceDetail,
                negative: negative,
                observedLocale: healthBefore.value.logicProUILocale,
                operationResults: operationResults,
                wireFrames: session.transcriptFrames,
                mutationRestoreRecords: mutationRestoreRecords,
                failureReason: nil
            )
        } catch let error as QualificationTransportError where error.requiresDriveAbort {
            // The support-bundle path has already decided whether cleanup was safe. Preserve its
            // quiescence/residual diagnosis even when the stopped candidate exited nonzero.
            _ = try? session.shutdown()
            throw error
        } catch {
            let outcome: QualificationSubprocessSession.ShutdownOutcome
            do {
                outcome = try session.shutdown()
            } catch {
                throw error
            }
            if !outcome.forced, outcome.status != 0 {
                throw QualificationTransportError.nonZeroExit(
                    status: outcome.status,
                    stderr: session.stderrTail
                )
            }
            throw error
        }
    }

    private static func appendingFailure(
        _ additionalFailure: String,
        to result: QualificationOperationResult
    ) -> QualificationOperationResult {
        let combined = [result.failureReason, additionalFailure]
            .compactMap { $0 }
            .joined(separator: " | ")
        return QualificationOperationResult(
            operationID: result.operationID,
            tool: result.tool,
            command: result.command,
            mutability: result.mutability,
            requestID: result.requestID,
            responseData: result.responseData,
            isError: result.isError,
            state: result.state,
            error: result.error,
            hint: result.hint,
            reason: result.reason,
            writeAttempted: result.writeAttempted,
            rowSelectionWriteAttempted: result.rowSelectionWriteAttempted,
            rowSelectionRestored: result.rowSelectionRestored,
            readbackSource: result.readbackSource,
            readbackRequestID: result.readbackRequestID,
            readbackData: result.readbackData,
            verification: result.verification,
            deadline: result.deadline,
            failureReason: combined,
            liveFixturePrecondition: result.liveFixturePrecondition,
            mutationRestore: result.mutationRestore,
            mutationRestoreRefusal: result.mutationRestoreRefusal
        )
    }

    private func initialize(_ session: QualificationSubprocessSession) throws -> QualificationHandshake {
        let result: InitializeResult = try session.request(
            id: 1,
            method: "initialize",
            params: [
                "protocolVersion": "2025-11-25",
                "capabilities": [:] as [String: Any],
                "clientInfo": ["name": "adr001b-qualification", "version": "1.0"],
            ],
            phase: "handshake",
            timeout: handshakeTimeout
        )
        try session.notify(method: "notifications/initialized")
        return QualificationHandshake(
            protocolVersion: result.protocolVersion,
            serverName: result.serverInfo.name,
            serverVersion: result.serverInfo.version
        )
    }

    private func health(
        _ session: QualificationSubprocessSession,
        id: Int,
        phase: String
    ) throws -> (value: QualificationHealth, stableData: Data) {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_system",
                "arguments": ["command": "health", "params": [:] as [String: Any]],
            ],
            phase: phase
        )
        guard result.isError != true else {
            throw QualificationTransportError.protocolViolation("\(phase): tool returned isError")
        }
        let text = try result.text(phase: phase)
        let wire: HealthResult = try Self.decodeInner(text, phase: phase)
        return (
            QualificationHealth(
                logicProRunning: wire.logicProRunning,
                logicProVersion: wire.logicProVersion,
                logicProBundleID: wire.logicProBundleID,
                logicProVariant: wire.logicProVariant,
                logicProUILocale: wire.logicProUILocale,
                processMetadataResolved: wire.processMetadataResolved,
                variants: wire.variants.compactMap { variant in
                    let mapped: LogicVariant
                    switch variant.variant {
                    case LogicProVariant.desktop.rawValue:
                        mapped = .desktop
                    case LogicProVariant.creatorStudio.rawValue:
                        mapped = .creatorStudio
                    default:
                        return nil
                    }
                    return QualificationVariantAvailability(
                        variant: mapped,
                        bundleID: variant.bundleID,
                        installed: variant.installed,
                        running: variant.running
                    )
                }
            ),
            try Self.stableHealthData(text, phase: phase)
        )
    }

    private func catalog(
        _ session: QualificationSubprocessSession,
        id: Int,
        phase: String
    ) throws -> (value: OperationCatalogSnapshot, stableData: Data) {
        let result: ResourceReadResult = try session.request(
            id: id,
            method: "resources/read",
            params: ["uri": "logic://system/operations"],
            phase: phase
        )
        guard let content = result.contents.first,
              content.uri == "logic://system/operations",
              let text = content.text else {
            throw QualificationTransportError.protocolViolation("\(phase): missing operations content")
        }
        return (
            try Self.decodeInner(text, phase: phase),
            try Self.stableCatalogData(text, phase: phase)
        )
    }

    private func traces(
        _ session: QualificationSubprocessSession,
        id: Int
    ) throws -> QualificationTraceList {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_system",
                "arguments": [
                    "command": "list_recent_traces",
                    "params": ["limit": 10],
                ],
            ],
            phase: "trace_roundtrip"
        )
        guard result.isError != true else {
            throw QualificationTransportError.protocolViolation(
                "trace_roundtrip: \(try result.text(phase: "trace_roundtrip"))"
            )
        }
        let wire: TraceListResult = try Self.decodeInner(
            result.text(phase: "trace_roundtrip"),
            phase: "trace_roundtrip"
        )
        guard wire.traceDisabled != true else {
            throw QualificationTransportError.protocolViolation("trace_roundtrip: trace_disabled")
        }
        return QualificationTraceList(traces: wire.traces.map {
            QualificationTraceEntry(
                traceID: $0.traceID,
                operationID: $0.operationID,
                phaseCount: $0.phaseCount,
                readbackState: $0.readbackState
            )
        })
    }

    private func trace(
        _ session: QualificationSubprocessSession,
        id: Int,
        traceID: String
    ) throws -> QualificationTraceDetail {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_system",
                "arguments": [
                    "command": "get_trace",
                    "params": ["trace_id": traceID],
                ],
            ],
            phase: "trace_get"
        )
        guard result.isError != true else {
            throw QualificationTransportError.protocolViolation("trace_get: tool returned isError")
        }
        let wire: TraceDetailResult = try Self.decodeInner(
            result.text(phase: "trace_get"),
            phase: "trace_get"
        )
        return QualificationTraceDetail(
            traceID: wire.traceID,
            operationID: wire.operationID,
            phases: wire.events.map(\.phase)
        )
    }

    static func operationRequestTimeout(for spec: OperationSpec) -> TimeInterval {
        spec.deadline.seconds + 5
    }

    static func readProbeRefreshTimeout() throws -> TimeInterval {
        guard let spec = OperationRegistry.spec(
            tool: "logic_system", command: "refresh_cache"),
              spec.id == .systemRefreshCache else {
            throw QualificationTransportError.protocolViolation(
                "read_probe_refresh: operation spec unavailable")
        }
        return operationRequestTimeout(for: spec)
    }

    private func operation(
        _ session: QualificationSubprocessSession,
        id: Int,
        spec: OperationSpec,
        traceID: String,
        sessionSnapshotID: String? = nil,
        preparedReadParams: [OperationID: [String: Any]] = [:],
        timeout: TimeInterval? = nil
    ) throws -> (text: String, isError: Bool) {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": spec.tool.rawValue,
                "arguments": [
                    "command": spec.command,
                    "params": Self.probeParams(
                        for: spec, traceID: traceID, sessionSnapshotID: sessionSnapshotID,
                        preparedReadParams: preparedReadParams),
                ],
            ],
            phase: "operation_probe.\(spec.id.rawValue)",
            timeout: timeout ?? Self.operationRequestTimeout(for: spec)
        )
        return (
            try result.text(phase: "operation_probe.\(spec.id.rawValue)"),
            result.isError == true
        )
    }

    private func pluginReadBoundaryRefresh(
        _ session: QualificationSubprocessSession,
        id: Int,
        timeout: TimeInterval
    ) throws -> (receipt: QualificationPluginReadRefreshReceipt?, isError: Bool) {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_system",
                "arguments": ["command": "refresh_cache", "params": [:]],
            ],
            phase: "plugin_read_probe_refresh",
            timeout: timeout
        )
        return (result.pluginReadRefreshReceipt, result.isError == true)
    }

    private func pluginInventory(
        _ session: QualificationSubprocessSession,
        id: Int,
        track: Int,
        phase: String
    ) throws -> Data {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_plugins",
                "arguments": [
                    "command": "get_inventory",
                    "params": ["track": track],
                ],
            ],
            phase: phase
        )
        return Data(try result.text(phase: phase).utf8)
    }

    /// #373 Phase B: the two history operations, and which way each one moves the stack.
    static let historyRestoreDirection: [OperationID: HistoryDirection] = [
        .editUndo: .undo,
        .editRedo: .redo,
    ]

    /// #373 Phase B: the marker operations that need a marker to exist before they can run, and
    /// the staged shape each one takes. See `markerStagedRestoreCycle`.
    static let markerStagedRestoreMode: [OperationID: MarkerStagedMode] = [
        .navigateRenameMarker: .rename,
        .navigateDeleteMarker: .delete,
    ]

    /// #373 Phase B: the mutating operations that move the playhead to a bar and are read back
    /// out of `logic://transport/state`.
    ///
    /// `navigate.goto_bar` and `transport.goto_position` are two dispatchers over one observable.
    /// Membership here is the claim that the operation takes a `bar` number and that the transport
    /// resource reports where the playhead ended up — not that the two commands are interchangeable
    /// for callers, which they are not: `goto_position` also accepts a `position` string and a
    /// SMPTE form that this cycle does not exercise.
    static let playheadRestoreOperations: Set<OperationID> = [
        .navigateGotoBar,
        .transportGotoPosition,
    ]

    static let playheadStepDirections: [OperationID: Int] = [
        .transportRewind: -1, .transportFastForward: 1,
    ]

    /// #373 Phase B: the mutating operations whose recipe is a reversible boolean toggle, and the
    /// `logic://tracks` field that independently reports each one.
    ///
    /// A table rather than a switch because the addition it invites is a ROW — an operation, plus
    /// the field a reader can check it against. An operation with no honest independent field does
    /// not belong here and must not be given one that merely correlates.
    static let booleanToggleReadbackField: [OperationID: String] = [
        .tracksMute: "isMuted",
        .tracksSolo: "isSoloed",
        .tracksArm: "isArmed",
    ]

    /// Did the operation's own envelope say the write DID NOT happen?
    ///
    /// The recipes used to refuse on `isError`, which is too strict by exactly the case Phase B
    /// exists for. Measured 2026-09-14: `navigate.goto_bar` answers **State B**, `success: true`,
    /// `verified: false`, `reason: readback_unavailable` — "the write landed but I could not
    /// confirm it" — and the playhead moved from bar 20 to bar 17. Refusing that means Phase B can
    /// never qualify the operations that most need it, because supplying the independent
    /// confirmation the operation could not get is the recipe's whole job.
    ///
    /// State C is different and still refuses: it is the contract's "the write itself didn't
    /// succeed". So the question asked here is narrow — did the operation say it failed — and the
    /// readback guards decide everything else.
    private static func mutationSaysItFailed(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // An unparseable answer is not a claim that the write landed.
            return true
        }
        if let state = object["state"] as? String { return state == "C" }
        if let success = object["success"] as? Bool { return !success }
        return true
    }

    /// Return a bounded wait only for the server's exact zero-write contention envelope after a
    /// deadline-abandoned holder. Healthy holders, unsafe replies, malformed values, and generic
    /// retry hints remain fail-closed and consume no qualification wait.
    private static func cleanupGateReclaimDelay(
        _ reply: (text: String, isError: Bool)
    ) -> TimeInterval? {
        guard reply.isError,
              let data = reply.text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["state"] as? String == "C",
              exactJSONBoolean(object["success"], equals: false),
              object["error"] as? String == "mutating_operation_in_progress",
              exactJSONBoolean(object["safe_to_retry"], equals: true),
              exactJSONBoolean(object["write_attempted"], equals: false),
              object["mutation_gate"] as? String == "reclaimable_after_grace",
              let delayNumber = object["gate_reclaim_after_sec"] as? NSNumber,
              CFGetTypeID(delayNumber) != CFBooleanGetTypeID() else { return nil }
        let delay = delayNumber.doubleValue
        guard
              delay.isFinite, delay >= 0,
              delay <= LogicProServer.mutationGateReclaimGraceSeconds else { return nil }
        return delay
    }

    private static func exactJSONBoolean(_ value: Any?, equals expected: Bool) -> Bool {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue == expected
    }

    /// One tool call with CALLER-SUPPLIED params.
    ///
    /// `operation(…)` above always sends `probeParams`, which for a mutating operation is the
    /// deliberate no-write probe. A Phase-B recipe has to send a real request, so it needs this.
    /// Kept separate rather than adding a parameter to `operation` so the no-write probe stays the
    /// only thing the sweep itself can send.
    /// `timeout` nil uses the transport's generic 10 s request bound, which is right for a resource
    /// read and WRONG for the operation a Phase-B cycle is exercising: the registry already says
    /// how long each operation may take, and a harness that gives up inside that window reports a
    /// timeout of its own making. Measured 2026-09-14 — with `tracks.arm`'s write path finally
    /// working, its cycle failed as `qualification_transport_timeout:phase_b.mutation` while the
    /// operation was still inside its own `.short` deadline, having done nothing wrong.
    private func invoke(
        _ session: QualificationSubprocessSession,
        id: Int,
        tool: String,
        command: String,
        params: [String: Any],
        phase: String,
        timeout: TimeInterval? = nil
    ) throws -> (text: String, isError: Bool) {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: ["name": tool, "arguments": ["command": command, "params": params]],
            phase: phase,
            timeout: timeout
        )
        return (try result.text(phase: phase), result.isError == true)
    }

    /// Read one track's mute state from the independent `logic://tracks` resource.
    ///
    /// The recipe below needs the SAME reading three times — before, after the write, and after the
    /// restore — and it must come from a source other than the write's own answer, or the cycle
    /// proves nothing. `logic://tracks` is that source.
    /// `awaiting` is the value the caller is WAITING FOR, and nil means "just read".
    ///
    /// A single refreshed read is enough for `mute` and `solo`, whose write and whose poller update
    /// land together. It is not enough for `arm`: measured 2026-09-14, once its write path finally
    /// worked, the cycle still refused with `isArmed did not move — observed false, expected true`
    /// while a manual drive of the same call moved the flag and read it back two seconds later.
    /// The write was fine and the reading was early.
    ///
    /// Waiting does not relax the assertion. The loop exits early ONLY on the value the caller has
    /// already decided is correct; a wrong value spends the whole budget and is returned as it is,
    /// to be judged by the guard that asked for it. Each attempt costs two ids, and the spent count
    /// is returned so the caller advances past them instead of reusing a later step's id.
    private func observedTrackFlag(
        _ session: QualificationSubprocessSession,
        id: Int,
        trackIndex: Int,
        field: String,
        phase: String,
        awaiting: Bool? = nil
    ) throws -> (value: Bool, raw: String, spent: Int) {
        // REFRESH FIRST. `logic://tracks` is served from a poller-backed cache, and without this
        // the read after the write returns the pre-write value — measured 2026-09-14: mute moved
        // `true -> false` in Logic and three consecutive reads still answered `true`, while the
        // same sequence with a refresh between them reported `true -> false -> true`. A cycle built
        // on the unrefreshed read would have compared a write against its own stale precondition
        // and called it a failure; the guard below caught exactly that and refused, which is how
        // this was found.
        var spent = 0
        var last: (Bool, String)?
        for attempt in 0..<6 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.8) }
            _ = try? invoke(
                session, id: id + spent, tool: "logic_system", command: "refresh_cache",
                params: [:], phase: "\(phase).refresh")
            spent += 1
            let data = try resourceReadback(
                session, id: id + spent, uri: "logic://tracks", phase: phase)
            spent += 1
            let raw = String(decoding: data, as: UTF8.self)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["data"] as? [[String: Any]],
                  trackIndex < rows.count,
                  let value = rows[trackIndex][field] as? Bool else {
                throw QualificationTransportError.protocolViolation(
                    "\(phase): logic://tracks did not report \(field) for track \(trackIndex)"
                )
            }
            last = (value, raw)
            if awaiting == nil || value == awaiting { break }
        }
        guard let last else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://tracks was never read for \(field)")
        }
        return (last.0, last.1, spent)
    }

    /// The index of the single selected track, or nil when none or more than one is selected.
    ///
    /// nil is the honest answer for "more than one", because a caller staging an EXCLUSIVE
    /// selection cannot restore a multi-selection it never captured.
    private func observedSelectedTrackIndex(
        _ session: QualificationSubprocessSession,
        id: Int,
        phase: String
    ) throws -> (index: Int?, spent: Int) {
        _ = try? invoke(
            session, id: id, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "\(phase).refresh")
        let data = try resourceReadback(session, id: id + 1, uri: "logic://tracks", phase: phase)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [[String: Any]] else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://tracks did not report any rows")
        }
        let selected = rows.enumerated().filter { ($0.element["isSelected"] as? Bool) == true }
        return (selected.count == 1 ? selected[0].offset : nil, 2)
    }

    /// Reads the starting state and stops the run, naming every unmet condition, unless it is the
    /// canonical one. It repairs nothing: a gate that quietly arranged its own start would hide
    /// the difference between the machine it was given and the machine it ran on.
    private func requireCanonicalStartingState(
        _ session: QualificationSubprocessSession,
        nextID: inout Int,
        windowFacts: @Sendable () -> QualificationStartingWindowFacts
    ) throws {
        let ui = uiObserver()
        let facts = windowFacts()
        var selectedCount: Int?
        let tracksID = nextID
        nextID += 2
        _ = try? invoke(
            session, id: tracksID, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "starting_state.tracks.refresh")
        if let data = try? resourceReadback(
            session, id: tracksID + 1, uri: "logic://tracks", phase: "starting_state.tracks") {
            selectedCount = QualificationStartingState.selectedTrackCount(tracksResource: data)
        }
        var stopped: Bool?
        if let transport = try? observedTransportMotion(
            session, nextID: &nextID, phase: "starting_state.transport") {
            stopped = transport.motion == .stopped
        }
        let unmet = QualificationStartingState.unmetConditions(
            QualificationStartingStateReadings(
                ui: ui, windowFacts: facts, selectedTrackCount: selectedCount,
                transportStopped: stopped))
        guard unmet.isEmpty else {
            throw QualificationTransportError.protocolViolation(unmet.joined(separator: " | "))
        }
    }

    /// The track a write recipe addresses: the one `logic://tracks` reads as selected.
    ///
    /// On Logic 13 a track write acts only on the selected track, so a recipe that addresses a
    /// fixed row targets a track the product cannot act on. The target is read back from Logic
    /// instead, and exactly one selected track is required: none or several is a refusal that says
    /// so, never a guess at a row.
    private func selectedTrackTarget(
        _ session: QualificationSubprocessSession,
        id: Int,
        phase: String
    ) throws -> (index: Int, spent: Int) {
        _ = try? invoke(
            session, id: id, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "\(phase).refresh")
        let data = try resourceReadback(session, id: id + 1, uri: "logic://tracks", phase: phase)
        guard let count = QualificationStartingState.selectedTrackCount(tracksResource: data) else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://tracks did not report the selection, so there is no selected "
                    + "track to address")
        }
        guard let index = QualificationStartingState.selectedTrackIndex(tracksResource: data) else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): \(count) tracks are selected and exactly one is required; the write "
                    + "recipe acts on the selected track and will not guess which")
        }
        return (index, 2)
    }

    /// #373 Phase B: the mutating operations whose recipe restores a VALUE rather than flipping a
    /// flag, and the `logic://tracks` field that independently reports each one.
    static let valueRestoreReadbackField: [OperationID: String] = [
        .mixerSetVolume: "level_db",
        .mixerSetPan: "pan",
    ]

    /// A row's value as it is read and written back: a level as Logic writes it, or a number.
    enum RestorableValue: Equatable, CustomStringConvertible {
        case level(String), number(Double)

        init?(_ json: Any?) {
            if let text = json as? String { self = .level(text) } else if let number = json as? Double { self = .number(number) } else { return nil }
        }
        var parameter: Any {
            switch self {
            case .level(let text): text
            case .number(let number): number
            }
        }
        var description: String { "\(parameter)" }

        /// Somewhere else, well clear of either end and on one of Logic's steps.
        var elsewhere: RestorableValue {
            switch self {
            case .level(let text): .level(text == "-12.0" ? "-20.0" : "-12.0")
            case .number(let number): .number(number > 0.5 ? max(0.1, number - 0.1) : min(0.9, number + 0.1))
            }
        }
    }

    /// The row's `track_ref` comes back with its value, and its absence is a refusal rather than a
    /// fallback. The cycle addresses the track by that reference; an index is a position, and the
    /// position of a row is not a property of the track sitting in it.
    private func observedTrackValue(
        _ session: QualificationSubprocessSession,
        id: Int,
        trackIndex: Int,
        field: String,
        phase: String
    ) throws -> (value: RestorableValue, raw: String, trackRef: String) {
        _ = try? invoke(
            session, id: id, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "\(phase).refresh")
        let data = try resourceReadback(session, id: id + 1, uri: "logic://tracks", phase: phase)
        let raw = String(decoding: data, as: UTF8.self)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [[String: Any]],
              trackIndex < rows.count,
              let value = RestorableValue(rows[trackIndex][field]) else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://tracks did not report \(field) for track \(trackIndex)"
            )
        }
        guard let trackRef = rows[trackIndex]["track_ref"] as? String, !trackRef.isEmpty else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://tracks row \(trackIndex) carries no track_ref, so this cycle has "
                    + "no identity to address. It does NOT fall back to the bare index: the index is "
                    + "what the identity exists to replace."
            )
        }
        return (value, raw, trackRef)
    }

    /// Put the value back after the cycle has failed somewhere between the write and its restore.
    ///
    /// Returns a sentence describing what happened, which the caller folds into the error it throws.
    /// A compensating restore that fails silently is worse than none: the sweep continues, the
    /// refusal is recorded, and nothing says the operator's mixer was left moved.
    private func compensateValue(
        _ session: QualificationSubprocessSession,
        spec: OperationSpec,
        field: String,
        trackIndex: Int,
        targetRef: String,
        value: RestorableValue,
        nextID: inout Int
    ) -> String {
        let callID = nextID
        nextID += 1
        do {
            let answer = try invoke(
                session, id: callID,
                tool: spec.tool.rawValue, command: spec.command,
                params: ["target_ref": targetRef, field: value.parameter],
                phase: "phase_b.compensate", timeout: spec.deadline.seconds + 5)
            if Self.mutationSaysItFailed(answer.text) {
                return "REFUSED, \(field) may still be moved: " + answer.text
            }
            // RE-READ. "sent" is not "landed": State B is accepted-but-unverified and is not State
            // C, so without this a compensating write the server took but that moved nothing read
            // identically to one that worked -- which is the exact condition this helper exists to
            // stop the sweep from walking past.
            let confirmID = nextID
            nextID += 2
            do {
                let seen = try observedTrackValue(
                    session, id: confirmID, trackIndex: trackIndex, field: field,
                    phase: "phase_b.compensate_readback")
                if seen.trackRef != targetRef {
                    return "sent and re-read, but row \(trackIndex) now holds \(seen.trackRef) "
                        + "rather than \(targetRef), so this reading does not describe the track "
                        + "that was moved"
                }
                return seen.value == value
                    ? "LANDED, \(field) re-read at \(value)"
                    : "SENT BUT NOT LANDED, \(field) re-read at \(seen.value), wanted \(value)"
            } catch {
                return "sent, but the confirming read failed, so whether \(field) came back is "
                    + "unknown: \(error)"
            }
        } catch {
            return "THREW, \(field) may still be moved: \(error)"
        }
    }

    /// #373 Phase B for a continuous control: pre-state → move → readback → restore → readback.
    ///
    /// WHAT THIS DOES NOT ASSERT, and why. The observed value is NOT required to equal the
    /// requested one: a pan request lands on the nearest of Logic's 128 steps. The operation's own
    /// oracle holds it to that step.
    ///
    /// What IS asserted is the pair that actually carries the claim:
    ///
    ///   * the value MOVED — an operation that did nothing cannot pass by agreeing with a stale
    ///     reading, which is the failure mode the boolean cycle found in the poller cache;
    ///   * the restore returns the pre-state EXACTLY, read back rather than assumed. Both measured
    ///     operations restore to the original bit pattern, so exactness is a real bar here and not
    ///     a hopeful one.
    private func valueRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        readbackField: String
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        let trackIndex = 0
        var nextID = id
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        let pre = try observedTrackValue(
            session, id: readStep(), trackIndex: trackIndex, field: readbackField,
            phase: "phase_b.pre_state")
        let target = pre.value.elsewhere

        // Everything from here can leave the operator's mixer moved, INCLUDING a call that throws:
        // a timeout is a statement about the answer, not about the effect. So every exit between
        // this point and a verified restore compensates, and says in the thrown error whether the
        // compensation landed. Without this the sweep recorded a refusal and walked on with the
        // fader still at `target`.
        // Only true once a request that could MOVE something has been issued. A refusal carrying
        // `write_attempted: false` is the contract saying nothing was written, and compensating
        // that path is not harmless: the compensating write drives the fader to `pre.value`, which
        // came from the poller-backed cache, so on a stale read it moves a fader the product left
        // alone to a value neither the product nor the operator chose.
        var writeMayHaveLanded = false
        func failing(_ message: String) -> QualificationTransportError {
            guard writeMayHaveLanded else { return .protocolViolation(message) }
            let note = compensateValue(
                session, spec: spec, field: readbackField, trackIndex: trackIndex,
                targetRef: pre.trackRef, value: pre.value, nextID: &nextID)
            return .protocolViolation(message + " | compensating restore: " + note)
        }
        func writeAttemptedIsExplicitlyFalse(_ text: String) -> Bool {
            guard let data = text.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return false }
            return object["write_attempted"] as? Bool == false
        }

        do {
            // Set BEFORE the call, not after: a timeout is a statement about the answer, not about
            // the effect, so a throw here can still have moved the fader.
            writeMayHaveLanded = true
            let mutation = try invoke(
                session, id: step(), tool: spec.tool.rawValue, command: spec.command,
                params: ["target_ref": pre.trackRef, readbackField: target.parameter],
                phase: "phase_b.mutation", timeout: spec.deadline.seconds + 5)
            guard !Self.mutationSaysItFailed(mutation.text) else {
                // The refusal's own word for it. `write_attempted: false` is the fail-closed shape
                // this repository refuses with everywhere, and it is the one case where the answer
                // is authoritative that nothing moved.
                if writeAttemptedIsExplicitlyFalse(mutation.text) { writeMayHaveLanded = false }
                throw failing("phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
            }
            let after = try observedTrackValue(
                session, id: readStep(), trackIndex: trackIndex, field: readbackField,
                phase: "phase_b.readback")
            // The row at this index must still be the SAME track. Logic reorders on selection, and
            // a cycle that read one track, wrote to another and "restored" the first one's value
            // onto it would satisfy every comparison below while corrupting a track it never named.
            guard after.trackRef == pre.trackRef else {
                throw failing("phase_b.readback: row \(trackIndex) changed identity mid-cycle — "
                    + "pre \(pre.trackRef), now \(after.trackRef)")
            }
            guard after.value != pre.value else {
                throw failing("phase_b.readback: \(readbackField) did not move from \(pre.value)")
            }
            let restore = try invoke(
                session, id: step(), tool: spec.tool.rawValue, command: spec.command,
                params: ["target_ref": pre.trackRef, readbackField: pre.value.parameter],
                phase: "phase_b.restore", timeout: spec.deadline.seconds + 5)
            guard !Self.mutationSaysItFailed(restore.text) else {
                throw failing("phase_b.restore: \(spec.id.rawValue) refused the restore: "
                    + restore.text)
            }
            let restored = try observedTrackValue(
                session, id: readStep(), trackIndex: trackIndex, field: readbackField,
                phase: "phase_b.restore_readback")
            guard restored.trackRef == pre.trackRef else {
                throw failing("phase_b.restore_readback: row \(trackIndex) changed identity — "
                    + "pre \(pre.trackRef), now \(restored.trackRef)")
            }
            guard restored.value == pre.value else {
                throw failing("phase_b.restore_readback: \(readbackField) not restored — observed "
                    + "\(restored.value), expected \(pre.value); the restore answered: "
                    + restore.text)
            }
            return (
                QualificationMutationRestoreRecord(
                    operationID: spec.id.rawValue,
                    preState: pre.raw,
                    mutation: mutation.text,
                    readback: after.raw,
                    restore: restore.text,
                    restoreReadback: restored.raw
                ),
                nextID
            )
        } catch {
            // NOT `catch let error as QualificationTransportError`. `observedTrackValue` calls
            // `try JSONSerialization.jsonObject(...)`, which raises an NSError on a malformed
            // `logic://tracks` body -- and that is reached from BOTH post-write readbacks. Narrowed
            // to the transport's own error type, such a body let a landed write exit this function
            // with no compensation at all, and the sweep's untyped catch recorded a refusal with no
            // note. The universal in the comment above has to be enforced by the catch, not
            // asserted next to one that is narrower than it.
            if let transportError = error as? QualificationTransportError,
               case .protocolViolation(let text) = transportError,
               text.contains("compensating restore:") {
                throw error          // `failing()` already compensated for this one
            }
            guard writeMayHaveLanded else { throw error }
            let note = compensateValue(
                session, spec: spec, field: readbackField, trackIndex: trackIndex,
                targetRef: pre.trackRef, value: pre.value, nextID: &nextID)
            throw QualificationTransportError.protocolViolation(
                "\(error) | compensating restore: " + note)
        }
    }

    /// #373 Phase B: transport operations whose effect is a boolean the transport resource reports,
    /// mapped to the state each one is supposed to leave behind.
    static let transportExpectedPlaying: [OperationID: Bool] = [
        .transportPlay: true,
        .transportStop: false,
        // Pause leaves Play ON with the playhead stationary. The cycle below distinguishes
        // that mode with two independent, tempo-separated position reads, not this bit alone.
        // `record` is deliberately NOT
        // here: its readback would be the same flag, and running it would write audio into the
        // fixture, which belongs to Phase C-live with a disposable project.
        .transportPause: true,
    ]

    enum TransportMotion: Equatable {
        case stopped, paused, moving

        var policyValue: QualificationMutationRestorePolicy.Motion {
            switch self {
            case .stopped: .stopped
            case .paused: .paused
            case .moving: .moving
            }
        }

        var restoreCommand: String {
            switch self {
            case .stopped: "stop"
            case .paused: "pause"
            case .moving: "play"
            }
        }
    }

    /// Record-local evidence only; a single Play-on snapshot cannot answer the motion question.
    static func recordedTransportMotion(_ raw: String) -> TransportMotion? {
        guard let data = raw.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = envelope["data"] as? [String: Any],
              let state = payload["state"] as? [String: Any],
              let playing = state["isPlaying"] as? Bool else { return nil }
        if !playing { return .stopped }
        guard let samples = envelope["qualification_motion_samples"] as? [[String: Any]],
              samples.count == 2,
              let gap = envelope["qualification_motion_gap_ms"] as? Double else { return nil }
        var positions: [String] = []
        var tempos: [Double] = []
        var cycles: [Bool?] = []
        for sample in samples {
            guard sample["source"] as? String == "ax_live",
                  sample["unverified"] as? Bool != true,
                  sample["ax_occluded"] as? Bool != true,
                  let body = sample["data"] as? [String: Any],
                  let value = body["state"] as? [String: Any],
                  value["isPlaying"] as? Bool == true,
                  let tempo = sample["observed_tempo"] as? Double,
                  let position = value["position"] as? String, !position.isEmpty,
                  let witness = value["positionReadback"] as? [String: Any],
                  witness["value"] as? String == position,
                  let components = witness["observedComponents"] as? [String],
                  components.starts(with: ["bar", "beat"]) else { return nil }
            positions.append(position)
            tempos.append(tempo)
            cycles.append(value["observedCycleEnabled"] as? Bool)
        }
        guard tempos[0] == tempos[1], envelope["observed_tempo"] as? Double == tempos[1],
              state["position"] as? String == positions[1],
              let required = TransportDispatcher.pauseStillnessGapNanoseconds(tempo: tempos[0]),
              gap >= Double(required) / 1_000_000 else { return nil }
        if positions[0] == positions[1] {
            // A loop can alias two sampled positions. Missing/ON Cycle is not proof of pause.
            guard cycles.allSatisfy({ cycle in
                guard let cycle else { return false }
                return !cycle
            }) else { return nil }
            return .paused
        }
        return .moving
    }

    private func observedPlaying(
        _ session: QualificationSubprocessSession,
        id: Int,
        phase: String
    ) throws -> (playing: Bool, raw: String) {
        _ = try? invoke(
            session, id: id, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "\(phase).refresh")
        let data = try resourceReadback(
            session, id: id + 1, uri: "logic://transport/state", phase: phase)
        let raw = String(decoding: data, as: UTF8.self)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["source"] as? String == "ax_live",
              object["unverified"] as? Bool != true,
              object["ax_occluded"] as? Bool != true,
              let payload = object["data"] as? [String: Any],
              let state = payload["state"] as? [String: Any],
              let playing = state["isPlaying"] as? Bool else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://transport/state did not report observed isPlaying")
        }
        return (playing, raw)
    }

    private func observedTransportMotion(
        _ session: QualificationSubprocessSession,
        nextID: inout Int,
        phase: String
    ) throws -> (motion: TransportMotion, raw: String) {
        let firstID = nextID
        nextID += 2
        let first = try observedPlaying(session, id: firstID, phase: phase)
        if !first.playing { return (.stopped, first.raw) }
        guard let data = first.raw.data(using: .utf8),
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tempo = envelope["observed_tempo"] as? Double,
              let gap = TransportDispatcher.pauseStillnessGapNanoseconds(tempo: tempo) else {
            throw QualificationTransportError.protocolViolation("\(phase): transport motion tempo unavailable")
        }
        Thread.sleep(forTimeInterval: Double(gap) / 1_000_000_000)
        let secondID = nextID
        nextID += 2
        let second = try observedPlaying(
            session, id: secondID, phase: "\(phase).motion_confirming")
        guard second.playing,
              let secondData = second.raw.data(using: .utf8),
              var secondEnvelope = try JSONSerialization.jsonObject(with: secondData) as? [String: Any] else {
            throw QualificationTransportError.protocolViolation("\(phase): Play changed while observing motion")
        }
        secondEnvelope["qualification_motion_samples"] = [envelope, secondEnvelope]
        secondEnvelope["qualification_motion_gap_ms"] = Double(gap) / 1_000_000
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: secondEnvelope,
            options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        guard let motion = Self.recordedTransportMotion(raw) else {
            throw QualificationTransportError.protocolViolation("\(phase): transport position motion unavailable")
        }
        return (motion, raw)
    }

    private func compensateTransportMotion(
        _ session: QualificationSubprocessSession,
        spec: OperationSpec,
        target: TransportMotion,
        nextID: inout Int,
        phase: String
    ) -> (verified: Bool, summary: String) {
        do {
            var observed = try observedTransportMotion(
                session,
                nextID: &nextID,
                phase: "\(phase).pre_state"
            )
            if observed.motion == target {
                return (true, "verified exact \(target) without a restore write")
            }

            var refusedReplies: [String] = []
            func writeAndObserve(
                _ command: String,
                expected: TransportMotion,
                stage: String
            ) throws -> (motion: TransportMotion, raw: String) {
                let requestID = nextID
                nextID += 1
                let reply = try invoke(
                    session,
                    id: requestID,
                    tool: spec.tool.rawValue,
                    command: command,
                    params: [:],
                    phase: stage,
                    timeout: spec.deadline.seconds + 5
                )
                if Self.mutationSaysItFailed(reply.text) {
                    refusedReplies.append(command)
                }
                let readback = try observedTransportMotion(
                    session,
                    nextID: &nextID,
                    phase: "\(stage)_readback"
                )
                guard readback.motion == expected else {
                    throw QualificationTransportError.protocolViolation(
                        "\(stage): residual \(readback.motion), expected \(expected)"
                    )
                }
                return readback
            }

            if target == .paused, observed.motion == .stopped {
                observed = try writeAndObserve(
                    "play", expected: .moving, stage: "\(phase).stage_moving")
            }
            if observed.motion != target {
                observed = try writeAndObserve(
                    target.restoreCommand, expected: target, stage: phase)
            }
            guard observed.motion == target else {
                return (
                    false,
                    "residual \(observed.motion), expected \(target)"
                )
            }
            if !refusedReplies.isEmpty {
                return (
                    false,
                    "restore reply refused for \(refusedReplies.joined(separator: ", ")); "
                        + "exact target \(target) observed"
                )
            }
            return (
                true,
                "verified exact \(target)"
            )
        } catch {
            return (
                false,
                "residual unverified: "
                    + Self.observedFailureReason(from: error, during: phase)
            )
        }
    }

    /// #373 Phase B for transport. Same five steps, with one extra obligation the others do not
    /// have: the operation must have somewhere to GO.
    ///
    /// `transport.play` proves nothing if the transport is already playing, and `stop` proves
    /// nothing if it is already stopped — the readback would agree without the operation doing
    /// anything, which is the exact shape the poller cache produced for mute. So the precondition
    /// is forced with the INVERSE operation first, and the session's real pre-state is recorded
    /// before any of that so the restore returns to where the operator actually was, not to the
    /// state this recipe manufactured.
    private func transportRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        expectedPlaying: Bool,
        beats: BeatsPositionHold? = nil,
        recovery: TransportRecoveryWitness? = nil
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        func step() -> Int { defer { nextID += 1 }; return nextID }
        let expected: TransportMotion = spec.id == .transportPause ? .paused : (expectedPlaying ? .moving : .stopped)
        let inverse = expected == .moving ? "stop" : "play"

        // With the display in use, Beats is held only to read the exact position: here, and after
        // the cycle. Every request and motion read runs in the original mode, which shows the tempo
        // that the product's pause (and play from a paused start) and the motion reads size their
        // stillness gap from; in Beats the real pause refused (PR 1625 native run).
        var origin: String?
        if let beats {
            origin = try beats.hold(unread: "nothing is started") {
                try awaitFourComponentOrigin(session, nextID: &nextID)
            }
            if let problem = beats.problem {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.display_mode: \(problem), so no request is sent in it; nothing is started")
            }
        }
        let pre = try observedTransportMotion(session, nextID: &nextID, phase: "phase_b.pre_state")
        // The start guard read a stationary transport earlier; this read is the one the change is
        // made from. With the display in use, moving here means no exact origin can be put back.
        if positionDisplay != nil, pre.motion == .moving {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: playback is moving at the recipe's own pre-state, so the exact "
                    + "playhead origin cannot be put back; nothing is changed")
        }
        // Playback moves the playhead, and restoring the MOTION does not bring it back: every
        // play, pause and stop cycle left the playhead elsewhere, and the next run started from
        // a different place (measured: 30.3 before a gate, 5.2 after). From a stopped or paused
        // start the exact position is read here and put back, verified, on every exit. A moving
        // start has no stationary origin to return to.
        let prePosition = pre.motion == .moving ? nil
            : beats != nil ? origin : Self.observedPlayheadPosition(pre.raw)
        if pre.motion != .moving, prePosition == nil {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: the playhead position did not read, so it could not be put "
                    + "back; nothing is moved")
        }
        var playheadRestoreAttempted = false
        var workMayHaveLanded = false
        // True once the recipe's own motion was read back at the pre-state. A later failure (the
        // playhead hold, a display-mode or lease loss) owes no motion recovery: a Stop would go to
        // whatever window is current, and the motion this recipe moved is already back.
        var motionVerifiedRestored = false
        do {
            if pre.motion == expected || (expected == .paused && pre.motion != .moving) {
                workMayHaveLanded = true
                let precondition = try invoke(
                    session, id: step(), tool: spec.tool.rawValue, command: inverse,
                    params: [:], phase: "phase_b.precondition")
                guard !Self.mutationSaysItFailed(precondition.text) else {
                    throw QualificationTransportError.protocolViolation(
                        "phase_b.precondition: \(spec.id.rawValue) refused the staging request: "
                            + precondition.text)
                }
                let staged = try observedTransportMotion(
                    session, nextID: &nextID, phase: "phase_b.precondition_readback")
                guard staged.motion == (expected == .moving ? .stopped : .moving) else {
                    throw QualificationTransportError.protocolViolation(
                        "phase_b.precondition: could not stage independent transport motion")
                }
            }
            workMayHaveLanded = true
            let mutation = try invoke(
                session, id: step(), tool: spec.tool.rawValue, command: spec.command,
                params: [:], phase: "phase_b.mutation",
                timeout: spec.deadline.seconds + 5)
            guard !Self.mutationSaysItFailed(mutation.text) else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                        + mutation.text)
            }
            let after = try observedTransportMotion(session, nextID: &nextID, phase: "phase_b.readback")
            guard after.motion == expected else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: independent transport motion differs from requested mode")
            }
            var restoreStagingMutation: String?
            var restoreStagingReadback: String?
            if pre.motion == .paused, after.motion == .stopped {
                let stage = try invoke(
                    session, id: step(), tool: spec.tool.rawValue,
                    command: "play", params: [:], phase: "phase_b.restore_precondition")
                guard !Self.mutationSaysItFailed(stage.text) else {
                    throw QualificationTransportError.protocolViolation(
                        "phase_b.restore_precondition: \(spec.id.rawValue) refused the moving stage: "
                            + stage.text)
                }
                let staged = try observedTransportMotion(
                    session, nextID: &nextID, phase: "phase_b.restore_precondition_readback")
                guard staged.motion == .moving else {
                    throw QualificationTransportError.protocolViolation(
                        "phase_b.restore_precondition_readback: transport did not reach moving")
                }
                restoreStagingMutation = stage.text
                restoreStagingReadback = staged.raw
            }
            let restore = try invoke(
                session, id: step(), tool: spec.tool.rawValue,
                command: pre.motion.restoreCommand, params: [:], phase: "phase_b.restore")
            guard !Self.mutationSaysItFailed(restore.text) else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.restore: \(spec.id.rawValue) refused the restore: "
                        + restore.text)
            }
            let restored = try observedTransportMotion(
                session, nextID: &nextID, phase: "phase_b.restore_readback")
            guard restored.motion == pre.motion else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.restore_readback: independent transport motion was not restored")
            }
            let record = QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw,
                stagingMutation: restoreStagingMutation,
                stagingReadback: restoreStagingReadback
            )
            guard record.verifiedCycleShape else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.restore_readback: recorded transport cycle did not verify")
            }
            motionVerifiedRestored = true
            func putPlayheadBack(at prePosition: String, observed: String?) throws {
                guard observed != prePosition else { return }
                playheadRestoreAttempted = true
                let fix = restorePlayhead(
                    session, nextID: &nextID, to: prePosition, phase: "phase_b.playhead_restore")
                guard fix.restored else {
                    throw QualificationTransportError.protocolViolation(
                        "phase_b.playhead_restore: \(fix.summary)")
                }
            }
            if let prePosition, let beats {
                try beats.hold(unread: "the playhead position is not read back") {
                    let now = try awaitFourComponentPosition(
                        session, nextID: &nextID, phase: "phase_b.playhead_readback")
                    try putPlayheadBack(at: prePosition, observed: now)
                }
            } else if let prePosition {
                try putPlayheadBack(at: prePosition, observed: Self.observedPlayheadPosition(restored.raw))
            }
            workMayHaveLanded = false
            return (record, nextID)
        } catch {
            guard workMayHaveLanded else { throw error }
            let compensation: (verified: Bool, summary: String) = motionVerifiedRestored
                ? (true, "motion already verified restored to \(pre.motion); no motion command sent")
                : compensateTransportMotion(
                    session,
                    spec: spec,
                    target: pre.motion,
                    nextID: &nextID,
                    phase: "phase_b.cleanup"
                )
            if let recovery {
                // Stopped, the exact position and (in the caller) the display mode are each read
                // back on their own. Unconfirmed halts the drive.
                let stopped = confirmStopped(
                    session, spec: spec, target: pre.motion, compensation: compensation,
                    nextID: &nextID)
                let position = confirmPosition(
                    session, origin: prePosition, stopped: stopped,
                    seekAlreadyAttempted: playheadRestoreAttempted, beats: beats, nextID: &nextID)
                recovery.record(stopped: stopped, position: position)
                let detail = "\(error) | compensating restore: \(compensation.summary) | "
                    + recovery.summary
                throw recovery.unconfirmed
                    ? QualificationTransportError.recoveryUnconfirmed(detail)
                    : QualificationTransportError.protocolViolation(detail)
            }
            var playhead = ""
            if let prePosition, !playheadRestoreAttempted {
                playhead = "; " + restorePlayhead(
                    session, nextID: &nextID, to: prePosition, phase: "phase_b.playhead_restore").summary
            }
            throw QualificationTransportError.protocolViolation(
                "\(error) | compensating restore: \(compensation.summary)\(playhead)"
            )
        }
    }

    /// Whether playback is stopped, read on its own. The compensation's verdict stands when it is
    /// confirmed; when it could not read the motion (a playing transport whose tempo does not read)
    /// and the start was stopped, one Stop is sent and `isPlaying` is read back. That read needs no
    /// tempo, and a transport that still plays is unconfirmed.
    private func confirmStopped(
        _ session: QualificationSubprocessSession,
        spec: OperationSpec,
        target: TransportMotion,
        compensation: (verified: Bool, summary: String),
        nextID: inout Int
    ) -> TransportRecoveryWitness.Verdict {
        if compensation.verified { return .confirmed("transport \(target); \(compensation.summary)") }
        guard target == .stopped else {
            return .unconfirmed("transport \(target) not confirmed; \(compensation.summary)")
        }
        let firstID = nextID
        nextID += 2
        if let first = try? observedPlaying(session, id: firstID, phase: "phase_b.recovery.stop_check"),
           !first.playing {
            return .confirmed("isPlaying read false")
        }
        let stopID = nextID
        nextID += 1
        let reply = try? invoke(
            session, id: stopID, tool: spec.tool.rawValue, command: "stop", params: [:],
            phase: "phase_b.recovery.stop", timeout: spec.deadline.seconds + 5)
        let afterID = nextID
        nextID += 2
        guard let after = try? observedPlaying(
            session, id: afterID, phase: "phase_b.recovery.stop_readback") else {
            return .unconfirmed("isPlaying did not read after Stop")
        }
        guard !after.playing else {
            return .unconfirmed("playback is still on after Stop"
                + (reply.map { Self.mutationSaysItFailed($0.text) ? " (Stop refused)" : "" } ?? ""))
        }
        return .confirmed("Stop sent, isPlaying read false")
    }

    /// Whether the playhead is at the exact origin, read on its own and only once playback is
    /// confirmed stopped (a seek during unconfirmed playback is what failed live). A position that
    /// already reads the origin needs no seek. Otherwise one seek is made, unless one was already
    /// attempted and failed: a refused seek is not repeated.
    private func confirmPosition(
        _ session: QualificationSubprocessSession,
        origin: String?,
        stopped: TransportRecoveryWitness.Verdict,
        seekAlreadyAttempted: Bool,
        beats: BeatsPositionHold? = nil,
        nextID: inout Int
    ) -> TransportRecoveryWitness.Verdict {
        guard let origin else { return .confirmed("no stationary origin was owed") }
        guard stopped.isConfirmed else {
            return .unconfirmed("not attempted: playback is not confirmed stopped")
        }
        func confirm() -> TransportRecoveryWitness.Verdict {
            let now: String?
            if beats != nil {
                // Just switched to Beats: the bar shows all four components a moment later.
                now = (try? awaitFourComponentPosition(
                    session, nextID: &nextID, phase: "phase_b.recovery.position")) ?? nil
            } else {
                let readID = nextID
                nextID += 2
                now = (try? observedTransportPosition(
                    session, id: readID, phase: "phase_b.recovery.position"))
                    .flatMap { Self.observedPlayheadPosition($0.raw) }
            }
            if now == origin { return .confirmed("read at \(origin), no seek needed") }
            guard !seekAlreadyAttempted else {
                return .unconfirmed("a seek to \(origin) was already attempted and failed; not repeated")
            }
            let fix = restorePlayhead(
                session, nextID: &nextID, to: origin, phase: "phase_b.recovery.playhead_restore")
            return fix.restored ? .confirmed(fix.summary) : .unconfirmed(fix.summary)
        }
        guard let beats else { return confirm() }
        // The exact position reads only in Beats, which is held for this read and the seek alone.
        do {
            return try beats.hold(unread: "the playhead position is not read", confirm)
        } catch {
            return .unconfirmed("position not read: \(error)")
        }
    }

    /// #373 Phase B for `tracks.select`. The moved thing is WHICH row carries `isSelected`, so the
    /// cycle checks both ends: the new row gained it and the old row lost it. Checking only the new
    /// row would pass a selection that added rather than moved.
    private func selectionRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        // Each read advances `nextID` by what it SPENT — a polled read costs more than two ids.
        let pre = try observedTrackFlag(
            session, id: nextID, trackIndex: 0, field: "isSelected",
            phase: "phase_b.pre_state")
        nextID += pre.spent
        // Select row 1 when row 0 holds the selection, and row 0 otherwise — always a real move.
        let target = pre.value ? 1 : 0
        let original = pre.value ? 0 : 1
        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["index": target], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        let gained = try observedTrackFlag(
            session, id: nextID, trackIndex: target, field: "isSelected",
            phase: "phase_b.readback", awaiting: true)
        nextID += gained.spent
        let lost = try observedTrackFlag(
            session, id: nextID, trackIndex: original, field: "isSelected",
            phase: "phase_b.readback_other", awaiting: false)
        nextID += lost.spent
        guard gained.value, !lost.value else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: selection did not MOVE — target \(gained.value), "
                    + "original \(lost.value)")
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["index": original], phase: "phase_b.restore",
            timeout: spec.deadline.seconds + 5)
        let restored = try observedTrackFlag(
            session, id: nextID, trackIndex: original, field: "isSelected",
            phase: "phase_b.restore_readback", awaiting: true)
        nextID += restored.spent
        guard restored.value else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: original row did not regain the selection")
        }
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: gained.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// The index of the marker carrying `name`, or nil. Marker indices are NOT append order: the
    /// list is sorted by POSITION and `create_marker` places its marker at the playhead, so a new
    /// marker lands wherever its bar sorts to. Assuming it arrives last is what made an earlier
    /// version of this recipe delete SOMEBODY ELSE'S marker while its count check still balanced —
    /// the cycle passed and the project lost a marker it was supposed to leave alone.
    private func markerIndex(named name: String, in raw: String) -> Int? {
        guard let data = raw.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = object["data"] as? [[String: Any]] else { return nil }
        return rows.firstIndex { ($0["name"] as? String) == name }
    }

    /// What a marker-list read is waiting FOR, and therefore when it may stop polling early.
    ///
    /// A count was the only condition this poll knew, and that is wrong for a rename: the list
    /// length does not move, so the first — stale — read satisfies it and the recipe judges the
    /// operation against a list taken before the write settled. Measured 2026-09-14:
    /// `rename_marker` was refused by its own cycle for a name change that Logic had in fact made.
    /// The settle condition has to name the thing the mutation actually changed.
    enum MarkerSettle: Sendable {
        /// Read once; the caller is not waiting for anything.
        case read
        /// Wait until the list holds exactly this many rows.
        case count(Int)
        /// Wait until every `present` name is in the list and no `absent` name is.
        case names(present: [String], absent: [String])
    }

    /// Why a `logic://markers` body is not a fresh, readable reading of the Marker List taken at or
    /// after `since`, or nil when it is one.
    ///
    /// Every marker decision in these recipes — which index to delete, rename or navigate to, and
    /// whether a probe is present or gone — is taken from this read, so it has to be the list as
    /// it stands now. The marker operations close the Marker List they open, and with it closed the
    /// product keeps its last rows and only marks them unreadable (`source: cache`). Those rows
    /// still parse: a cleanup that took its index from them deleted index 0 again after its probe
    /// was gone, and index 0 was then the user's marker. A readable, recent body is not enough
    /// either — the create's own readback lands in the cache before the list closes, and a refresh
    /// that misses the poller's marker tick serves it unchanged. So the read must have been made
    /// AFTER `since`, the moment the caller began this observation (after its last write).
    static func markerReadRefusal(_ data: Data, since: Date) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "the body is not a JSON object"
        }
        let cause = (object["reason"] as? String).map { ", reason \($0)" } ?? ""
        if let refusal = QualificationReadbackFreshness.verdict(
            for: data, uri: "logic://markers", verification: .readbackRequired, deadline: .short
        ).refusalReason {
            return "\(refusal) (source \(object["source"] as? String ?? "absent")\(cause))"
        }
        guard let stamp = object["fetched_at"] as? String,
              let fetched = ISO8601DateFormatter.cacheFormatter.date(from: stamp) else {
            return "readback_fetched_at_unknown"
        }
        // The stamp carries milliseconds; compare against `since` truncated to the same grain so a
        // read in the same millisecond is not refused for the formatter's rounding.
        let floor = Date(timeIntervalSince1970: (since.timeIntervalSince1970 * 1000).rounded(.down) / 1000)
        guard fetched >= floor else {
            return "readback_predates_this_read (fetched_at \(stamp))"
        }
        guard object["data"] is [[String: Any]] else { return "readback_rows_absent" }
        return nil
    }

    private func observedMarkerCount(
        _ session: QualificationSubprocessSession,
        id: Int,
        settling: MarkerSettle,
        phase: String
    ) throws -> (count: Int, raw: String, spent: Int) {
        // POLLS rather than reads once. The marker list settles more slowly than the other
        // resources this file reads: measured 2026-09-14, a delete that had actually taken effect
        // still read as present immediately after `refresh_cache`, and answered correctly a couple
        // of seconds later. Reading once would make this recipe flaky and — worse — would report a
        // working operation as one that did nothing.
        //
        // `settling` is what the caller is waiting FOR, and `.read` means "just read". Waiting is
        // not relaxing the assertion: the loop exits early only on the state the caller already
        // decided is correct, and a wrong state simply runs out the budget and is returned as it
        // is, to be judged by the guard that asked.
        //
        // ONLY A FRESH READ COUNTS (`markerReadRefusal`). A body that is not one is skipped, never
        // returned; if no attempt produces one this THROWS, so a caller has no rows to act on and
        // stops — before staging when it has not written yet, and without deleting in a cleanup.
        let since = Date()
        var spent = 0
        var last: (Int, String)?
        var refusal = "no read was made"
        for attempt in 0..<6 {
            // WAIT between attempts. The first version polled with no delay, so six attempts
            // finished in well under a second — far too fast for this list. Measured 2026-09-14: a
            // `delete_marker` at the correct index still showed the marker 1.8 s later and was gone
            // by 3 s. A poll that spins is not waiting; it is reading the same stale answer six
            // times and then reporting it as the truth.
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.8) }
            _ = try? invoke(
                session, id: id + spent, tool: "logic_system", command: "refresh_cache",
                params: [:], phase: "\(phase).refresh")
            spent += 1
            let data = try resourceReadback(
                session, id: id + spent, uri: "logic://markers", phase: phase)
            spent += 1
            let raw = String(decoding: data, as: UTF8.self)
            if let reason = Self.markerReadRefusal(data, since: since) {
                refusal = reason
                continue
            }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let rows = (object?["data"] as? [[String: Any]]) ?? []
            last = (rows.count, raw)
            let names = Set(rows.compactMap { $0["name"] as? String })
            let settled: Bool = switch settling {
            case .read: true
            case .count(let expected): rows.count == expected
            case .names(let present, let absent):
                present.allSatisfy(names.contains) && !absent.contains(where: names.contains)
            }
            if settled { break }
        }
        guard let last else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://markers gave no fresh, readable marker list (\(refusal)), so there is "
                    + "no marker identity to act on and nothing is written or deleted on it")
        }
        return (last.0, last.1, spent)
    }

    /// Removes what a marker cycle staged, found BY NAME on a fresh read before the delete.
    ///
    /// At most ONE delete is sent while its effect is unconfirmed. After a delete — this cleanup's
    /// own, or one the cycle already sent (`deletePending`) — the next read waits for the names to
    /// be gone, and if they still read present when that wait runs out, nothing more is sent: the
    /// list settles slowly and keeps showing a deleted row, freshly read, and a second delete at
    /// that row's index lands on whatever marker moved into it, which is the user's. A read that is
    /// not fresh ends the cleanup the same way. Either way the marker may remain, and the witness
    /// says so rather than guessing at an index.
    private func removeStagedMarkers(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        names: [String],
        deletePending: Bool,
        tool: String,
        cleanup: PhaseCCleanupWitness
    ) {
        var cleanupID = id
        var deleted = deletePending
        for _ in 0..<2 {
            let seen: (count: Int, raw: String, spent: Int)
            do {
                seen = try observedMarkerCount(
                    session, id: cleanupID,
                    settling: deleted ? .names(present: [], absent: names) : .read,
                    phase: "phase_b.cleanup_readback")
            } catch {
                cleanup.note("withheld, \(names.joined(separator: " or ")) may remain: \(error)")
                return
            }
            cleanupID += seen.spent
            guard let index = names.lazy.compactMap({ markerIndex(named: $0, in: seen.raw) }).first else {
                cleanup.note(deleted ? "removed" : "nothing staged remains")
                return
            }
            guard !deleted else {
                cleanup.note("withheld, \(names.joined(separator: " or ")) still reads present after "
                    + "delete_marker, so that delete's effect is unconfirmed and no further delete is "
                    + "sent; it may remain")
                return
            }
            _ = try? invoke(
                session, id: cleanupID, tool: tool, command: "delete_marker",
                params: ["index": index], phase: "phase_b.cleanup")
            cleanupID += 1
            deleted = true
            cleanup.note("delete_marker index \(index)")
        }
    }

    /// #373 Phase B for the project tempo.
    ///
    /// `transport.set_tempo` refuses when the project holds more than one tempo event — Logic
    /// answers that edit with a modal alert and the operation reports
    /// `readback_lost_after_write` (#304). That refusal arrives here as a State C mutation and the
    /// cycle declines, which is the right outcome: a fixture with a tempo map cannot qualify this
    /// operation through the control bar, and pretending otherwise would be the grader looking
    /// away.
    private func tempoRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        func tempo(of raw: String, phase: String) throws -> Double {
            guard let data = raw.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let payload = object["data"] as? [String: Any],
                  let state = payload["state"] as? [String: Any],
                  let value = state["tempo"] as? Double else {
                throw QualificationTransportError.protocolViolation(
                    "\(phase): logic://transport/state did not report tempo")
            }
            return value
        }

        let pre = try observedTransportPosition(session, id: readStep(), phase: "phase_b.pre_state")
        let preTempo = try tempo(of: pre.raw, phase: "phase_b.pre_state")
        // A few BPM away, inside the operation's own 5...990 range and far enough that the
        // readback cannot agree by rounding.
        let target = preTempo > 100 ? preTempo - 6 : preTempo + 6
        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["bpm": target], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        var needsRestore = true
        defer {
            if needsRestore {
                _ = try? invoke(
                    session, id: nextID + 900, tool: spec.tool.rawValue, command: spec.command,
                    params: ["bpm": preTempo], phase: "phase_b.cleanup",
            timeout: spec.deadline.seconds + 5)
            }
        }
        let after = try observedTransportPosition(session, id: readStep(), phase: "phase_b.readback")
        let afterTempo = try tempo(of: after.raw, phase: "phase_b.readback")
        guard afterTempo != preTempo else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: tempo did not move from \(preTempo)")
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["bpm": preTempo], phase: "phase_b.restore",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: \(spec.id.rawValue) refused the restore: "
                    + restore.text)
        }
        let restored = try observedTransportPosition(
            session, id: readStep(), phase: "phase_b.restore_readback")
        let restoredTempo = try tempo(of: restored.raw, phase: "phase_b.restore_readback")
        guard restoredTempo == preTempo else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: tempo is \(restoredTempo), expected \(preTempo)")
        }
        needsRestore = false
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    static let offlineReadUnsavedFixtureProbePath = "/__qualification_probe__/unsaved-fixture.logicx"

    /// The open fixture's saved file path, from `logic://project/info`. Throws when the project
    /// is unsaved (no file path) or the read is not about the current document.
    private func fixtureProjectFilePath(
        _ session: QualificationSubprocessSession,
        id: Int,
        phase: String
    ) throws -> String {
        let bytes = try resourceReadback(session, id: id, uri: "logic://project/info", phase: phase)
        guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              envelope["identity_source"] as? String == "current_document_project_file",
              let data = envelope["data"] as? [String: Any],
              let path = data["filePath"] as? String, path.hasPrefix("/"), path.hasSuffix(".logicx"),
              FileManager.default.fileExists(atPath: path) else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): the fixture project is not saved to a .logicx file")
        }
        return path
    }

    /// Operations whose Phase B recipe closes the fixture and reopens the same file. Their
    /// UI invariant compares by document (`QualificationUIInvariants.WindowIdentity.document`);
    /// the recipe itself verifies the reopened document is the fixture file and puts the keyboard
    /// back on the track group.
    static let documentReopeningOperations: Set<OperationID> = [.projectOfflineEdit]

    /// #1906 Phase B for `project.offline_edit`.
    ///
    /// The editor refuses while Logic holds any document, so the cycle closes the fixture (saving
    /// it, so its file is what Logic showed), copies it into a folder this verifier creates beside
    /// it, and asks for a tempo edit from that copy to a new destination. The independent reading
    /// is Logic itself: the cycle opens the edited copy and reads its tempo from
    /// `logic://transport/state`, never from the edit's own receipt. The restore puts the fixture
    /// back in front and removes the verifier's folder; the fixture file itself is never edited.
    private func offlineEditRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        func step() -> Int { defer { nextID += 1 }; return nextID }
        func tempo(of raw: String, phase: String) throws -> Double {
            guard let data = raw.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["unverified"] as? Bool != true,
                  let payload = object["data"] as? [String: Any],
                  let state = payload["state"] as? [String: Any],
                  let value = (state["tempo"] as? NSNumber)?.doubleValue else {
                throw QualificationTransportError.protocolViolation(
                    "\(phase): logic://transport/state did not report tempo")
            }
            return value
        }
        /// Reads until the tempo equals `expected`, at most `attempts` times one second apart; the
        /// last reading is returned as it is when it never does, for the caller's guard to judge.
        func settledTransport(_ phase: String, expected: Double, attempts: Int = 8) throws -> (raw: String, tempo: Double) {
            var last: (raw: String, tempo: Double)?
            for attempt in 0..<attempts {
                if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
                let read = try observedTransportPosition(session, id: nextID, phase: phase)
                nextID += read.spent
                let value = try tempo(of: read.raw, phase: phase)
                last = (read.raw, value)
                if abs(value - expected) < 0.01 { break }
            }
            guard let last else { throw QualificationTransportError.protocolViolation("\(phase): no reading") }
            return last
        }
        func succeeded(_ raw: String) -> Bool {
            guard let data = raw.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            if let state = object["state"] as? String { return state == "A" || state == "B" }
            return object["success"] as? Bool == true
        }
        func project(_ command: String, _ params: [String: Any], _ phase: String) throws -> String {
            let reply = try invoke(session, id: step(), tool: "logic_project", command: command,
                                   params: params, phase: phase, timeout: 90)
            guard !reply.isError, !Self.mutationSaysItFailed(reply.text), succeeded(reply.text) else {
                throw QualificationTransportError.protocolViolation(
                    "\(phase): logic_project \(command) refused: " + reply.text)
            }
            return reply.text
        }

        let fixture = try fixtureProjectFilePath(session, id: step(), phase: "phase_b.project")
        let preRead = try observedTransportPosition(session, id: nextID, phase: "phase_b.pre_state")
        nextID += preRead.spent
        let preTempo = try tempo(of: preRead.raw, phase: "phase_b.pre_state")
        let target = preTempo > 100 ? preTempo - 6 : preTempo + 6

        let fm = FileManager.default
        let work = URL(fileURLWithPath: fixture).deletingLastPathComponent()
            .appendingPathComponent("lpm-qualification-offline-\(UUID().uuidString.lowercased())", isDirectory: true)
        guard !fm.fileExists(atPath: work.path) else {
            throw QualificationTransportError.protocolViolation("phase_b.stage: the verifier folder already exists")
        }
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        // Only the folder this cycle created, by its exact UUID path, is ever removed.
        defer { try? fm.removeItem(at: work) }

        _ = try project("close", ["confirmed": true, "saving": "yes"], "phase_b.close_fixture")
        var fixtureClosed = true
        defer {
            if fixtureClosed {
                _ = try? invoke(session, id: nextID + 900, tool: "logic_project", command: "open",
                                params: ["path": fixture, "confirmed": true], phase: "phase_b.cleanup", timeout: 90)
            }
        }
        let source = work.appendingPathComponent("Source.logicx")
        let destination = work.appendingPathComponent("Edited.logicx")
        try fm.copyItem(at: URL(fileURLWithPath: fixture), to: source)

        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["source": source.path, "destination": destination.path, "confirmed": true,
                     "edits": [["field": "tempo", "value": target]]],
            phase: "phase_b.mutation", timeout: spec.deadline.seconds + 5)
        guard !mutation.isError, !Self.mutationSaysItFailed(mutation.text), succeeded(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: " + mutation.text)
        }

        _ = try project("open", ["path": destination.path, "confirmed": true], "phase_b.open_edited")
        let after = try settledTransport("phase_b.readback", expected: target)
        _ = try? project("close", ["confirmed": true, "saving": "no"], "phase_b.close_edited")
        guard abs(after.tempo - target) < 0.01 else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: Logic shows \(after.tempo) BPM for the edited copy, expected \(target)")
        }

        let restore = try project("open", ["path": fixture, "confirmed": true], "phase_b.restore")
        fixtureClosed = false
        try fm.removeItem(at: work)
        let restored = try settledTransport("phase_b.restore_readback", expected: preTempo)
        guard restored.tempo == preTempo, !fm.fileExists(atPath: work.path) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: tempo is \(restored.tempo), expected \(preTempo)")
        }
        // The restore is the same document reopened: Logic's current document is the fixture file.
        let reopened = try fixtureProjectFilePath(session, id: step(), phase: "phase_b.restore_document")
        guard URL(fileURLWithPath: reopened).standardizedFileURL == URL(fileURLWithPath: fixture).standardizedFileURL else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_document: Logic reopened \(reopened), not the fixture \(fixture)")
        }
        // Reopening lands the keyboard on the track contents; the run started on the track group.
        guard let trackGroupFocuser else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_focus: this transport cannot put the keyboard back on the track group")
        }
        if let reason = trackGroupFocuser() {
            throw QualificationTransportError.protocolViolation("phase_b.restore_focus: \(reason)")
        }
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: preRead.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// #373 Phase B for the playhead — `navigate.goto_bar` today.
    ///
    /// The restore target is read out of the pre-state's own position string rather than assumed,
    /// so the playhead goes back to the bar the operator was actually on. How many components that
    /// string carries depends on the control bar's display mode (#304), so only the leading BAR is
    /// parsed and compared — the finer components are whatever the mode happens to expose and
    /// comparing them would make this recipe fail on a display setting rather than on the operation.
    /// The bar number the transport reports, out of a `logic://transport/state` body.
    private func observedBar(of raw: String, phase: String) throws -> Int {
        guard let data = raw.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let payload = object["data"] as? [String: Any],
              let state = payload["state"] as? [String: Any],
              let position = state["position"] as? String,
              let leading = position.split(separator: ".").first,
              let value = Int(leading) else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): could not read a bar out of the transport position")
        }
        return value
    }

    /// #373 Phase B for `navigate.goto_marker`.
    ///
    /// The operation needs a marker to go TO, and it must be somewhere the playhead is not, or the
    /// readback would agree without the operation having moved anything. So the cycle stages both:
    /// it parks the playhead at a bar of its own choosing, drops a marker there, brings the
    /// playhead back, and only then asks `goto_marker` to find it.
    ///
    /// The marker is identified BY NAME in the request as well as in the cleanup — `goto_marker`
    /// accepts an index, and using one would make the cycle depend on the position-sorted order
    /// that has already caused one destructive defect in this file.
    private func markerNavigationRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        cleanup: PhaseCCleanupWitness
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        let probeName = "qualification_phase_b_probe"
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        let origin = try observedTransportPosition(
            session, id: readStep(), phase: "phase_b.stage_precondition")
        let originBar = try observedBar(of: origin.raw, phase: "phase_b.stage_precondition")
        guard let originPosition = Self.observedPlayheadPosition(origin.raw) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage_precondition: the playhead position did not read, so it could not "
                    + "be put back; nothing is moved")
        }
        let markerBar = originBar > 4 ? originBar - 3 : originBar + 3

        let existing = try observedMarkerCount(
            session, id: nextID, settling: .read, phase: "phase_b.stage_precondition")
        nextID += existing.spent
        guard markerIndex(named: probeName, in: existing.raw) == nil else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage_precondition: a marker named \(probeName) is already in the "
                    + "project — an earlier run left it, and this cycle cannot tell its own marker "
                    + "from that one")
        }
        // FROM THE PARK ON THE PLAYHEAD IS MOVED, so every exit puts it back at the exact position
        // it read, verified. Registered before the marker cleanup below, so it runs after it.
        // A refusal after the park used to leave the playhead here, and the next run then started
        // with the selected region out of view and refused its starting state.
        var playheadOwed = true
        defer {
            if playheadOwed {
                var restoreID = nextID + 950
                cleanup.note(restorePlayhead(
                    session, nextID: &restoreID, to: originPosition, phase: "phase_b.playhead_restore").summary)
            }
        }
        _ = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: "goto_bar",
            params: ["bar": markerBar], phase: "phase_b.stage")
        let parked = try observedTransportPosition(session, id: readStep(), phase: "phase_b.stage")
        guard try observedBar(of: parked.raw, phase: "phase_b.stage") == markerBar else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage: could not park the playhead at bar \(markerBar), so a marker "
                    + "dropped here would not be where this cycle thinks it is")
        }
        let staged = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: "create_marker",
            params: ["name": probeName], phase: "phase_b.stage")
        guard !Self.mutationSaysItFailed(staged.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage: create_marker refused, so there is nothing for "
                    + "\(spec.id.rawValue) to navigate to: " + staged.text)
        }
        // A MARKER NOW EXISTS. Every exit removes it, and the removal is verified — see
        // `markerCreateRestoreCycle` for why an unchecked delete is not a removal.
        defer {
            removeStagedMarkers(
                session, startingAt: nextID + 900, names: [probeName], deletePending: false,
                tool: spec.tool.rawValue, cleanup: cleanup)
        }
        let listed = try observedMarkerCount(
            session, id: nextID, settling: .names(present: [probeName], absent: []),
            phase: "phase_b.stage_readback")
        nextID += listed.spent
        guard markerIndex(named: probeName, in: listed.raw) != nil else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage_readback: \(probeName) never appeared in the marker list")
        }
        _ = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: "goto_bar",
            params: ["bar": originBar], phase: "phase_b.stage_return")
        let pre = try observedTransportPosition(session, id: readStep(), phase: "phase_b.pre_state")
        let preBar = try observedBar(of: pre.raw, phase: "phase_b.pre_state")
        guard preBar != markerBar else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: the playhead is already at the marker's bar \(markerBar), so "
                    + "arriving there would prove nothing")
        }

        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["name": probeName], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        let after = try observedTransportPosition(session, id: readStep(), phase: "phase_b.readback")
        let afterBar = try observedBar(of: after.raw, phase: "phase_b.readback")
        guard afterBar == markerBar else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: playhead is at bar \(afterBar), expected the marker's bar "
                    + "\(markerBar)")
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: "goto_bar",
            params: ["bar": preBar], phase: "phase_b.restore")
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: goto_bar refused the restore: " + restore.text)
        }
        let restored = try observedTransportPosition(
            session, id: readStep(), phase: "phase_b.restore_readback")
        let restoredBar = try observedBar(of: restored.raw, phase: "phase_b.restore_readback")
        guard restoredBar == preBar else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: playhead is at bar \(restoredBar), expected \(preBar)")
        }
        // Exact, not just the bar: the cycle's own return is a goto_bar, which lands on the bar's
        // first beat. A failed exact move is a failed restore: it is thrown, so no cycle record is
        // kept for a playhead that is not where it started (the defer above tries once more).
        if Self.observedPlayheadPosition(restored.raw) != originPosition {
            let fix = restorePlayhead(
                session, nextID: &nextID, to: originPosition, phase: "phase_b.playhead_restore")
            guard fix.restored else {
                throw QualificationTransportError.protocolViolation("phase_b.playhead_restore: \(fix.summary)")
            }
        }
        playheadOwed = false
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// The playhead as `logic://transport/state` shows it (`data.state.position`), or nil unless it
    /// is an origin a restore can be verified against: a LIVE read (`source: ax_live`, not flagged
    /// `unverified`) whose `positionReadback` carries all four components (bar, beat, subdivision,
    /// tick) with the same value as `position`. `position` alone is the display default `1.1.1.1`
    /// when the controls were unreadable; a cache snapshot (what the resource answers when the live
    /// read failed) says where the playhead WAS; and a readback that stops at bar and beat cannot
    /// say what subdivision and tick to put back. None of those is an origin.
    static func observedPlayheadPosition(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              envelope["source"] as? String == "ax_live",
              envelope["unverified"] == nil || exactJSONBoolean(envelope["unverified"], equals: false),
              let payload = envelope["data"] as? [String: Any],
              let state = payload["state"] as? [String: Any],
              let position = state["position"] as? String,
              let witness = state["positionReadback"] as? [String: Any],
              witness["value"] as? String == position,
              witness["observedComponents"] as? [String] == ["bar", "beat", "subdivision", "tick"],
              gotoPositionRequest(for: position) != nil else { return nil }
        return position
    }

    /// The `goto_position` request for an observed origin: its exact four components, or nil when
    /// the position is not four integers a `goto_position` accepts. Nothing is padded — a padded
    /// request would restore to a position the playhead was never at.
    static func gotoPositionRequest(for observed: String) -> String? {
        let parts = observed.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts.allSatisfy({ Int($0) != nil }) else { return nil }
        return TransportDispatcher.isValidPositionString(observed) ? observed : nil
    }

    /// A `goto_position` error reply that proves the Go To Position dialog was submitted and closed
    /// and that only the dispatcher's immediate POST-write transport read failed
    /// (`TransportDispatcher.finalizeGotoPositionResult`: the channel's State B receipt plus
    /// `verification_source` and `post_write_readback: unavailable`, as an error). A failed
    /// pre-write read with a good post-write read carries `verification_withheld` instead and is not it. Every field is exact. A State C, a submission that is
    /// indeterminate or unattempted, a dialog not observed closed, an unknown input target and a
    /// reply for another position are not it: they stay refusals.
    static func gotoPositionSubmittedButUnread(_ text: String, requested: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["state"] as? String == "B",
              exactJSONBoolean(object["success"], equals: true),
              exactJSONBoolean(object["verified"], equals: false),
              object["reason"] as? String == "readback_unavailable",
              object["requested"] as? String == requested,
              object["via"] as? String == "dialog",
              exactJSONBoolean(object["dialog_submission_attempted"], equals: true),
              object["dialog_cleanup"] as? String == "closed",
              exactJSONBoolean(object["write_attempted"], equals: true),
              object["verification_source"] as? String == "transport_state",
              object["post_write_readback"] as? String == "unavailable",
              object["verification_withheld"] == nil,
              object["dialog_input_target"] as? String != "unknown",
              object["fallback_unsafe"] == nil,
              object["write_attempted_indeterminate"] == nil,
              object["dialog_submission_indeterminate"] == nil else { return false }
        return true
    }

    /// The control bar held in Beats for the reads that need the four-component playhead, and given
    /// back to the original mode after each one (`hold`). A bar found in Beats is never switched or
    /// given back, and `hold` then only runs its body.
    final class BeatsPositionHold {
        let display: QualificationPositionDisplay
        let original: String
        /// False when the bar was found in Beats: nothing is switched, so nothing is given back.
        let switches: Bool
        /// The first give-back that was not confirmed. Once set, the bar is not switched again.
        private(set) var problem: String?
        /// True once the menu was opened to switch the bar to Beats, whatever came of it. From then
        /// on the original mode has to be read back before the cycle can end.
        private(set) var switchAttempted = false
        /// True once a lease was given back and both readings said the original.
        private(set) var givenBack = false

        init(display: QualificationPositionDisplay, original: String) {
            self.display = display
            self.original = original
            switches = !ControlBarDisplayMode.isBeatsMode(original)
        }

        private func refusal(_ detail: String) -> QualificationTransportError {
            .protocolViolation("phase_b.display_mode: \(detail)")
        }

        /// Restores the mode a switch found and reads it back both ways; nil when both say the original.
        private func giveBack(_ lease: ControlBarDisplayMode.Lease) -> String? {
            if case .refused(let reason) = display.restore(lease) {
                return "display mode was not restored to \(original) (\(reason))"
            }
            guard let now = display.read() else {
                return "display mode could not be read again after the restore to \(original)"
            }
            guard now == original else {
                return "display mode reads \(now) after the restore, expected \(original)"
            }
            let checked = display.readChecked()
            return checked == original ? nil
                : "display mode's checked menu item reads \(checked ?? "nothing") after the restore, "
                    + "expected \(original)"
        }

        /// Switches to Beats, confirms it by a readback, runs `body`, and gives the mode back however
        /// `body` ends. A switch that is refused or not confirmed runs nothing (`unread` says what is
        /// therefore not done); a give-back that is not confirmed is kept in `problem`.
        func hold<T>(unread: String, _ body: () throws -> T) throws -> T {
            guard switches else { return try body() }
            if let problem { throw refusal("\(problem); \(unread)") }
            // Just before the menu is opened to switch, both readings must still say the original:
            // a switch leases whatever is checked then, and putting that back is not the original.
            guard display.read() == original, display.readChecked() == original else {
                throw refusal("the control bar's display mode is no longer \(original) just before "
                    + "it would be switched; \(unread)")
            }
            let lease: ControlBarDisplayMode.Lease
            switchAttempted = true
            switch display.selectBeats() {
            case .switched(let held):
                lease = held
            case .unavailable(let reason):
                throw refusal("display mode could not be switched to Beats (\(reason)); \(unread)")
            case .unsettled(let held, let reason):
                // Without a lease nothing can be given back, and nothing proves the original mode
                // on the original control (the window may have changed): that is unconfirmed, and
                // a later matching popup or checked item, possibly of another window, cannot clear it.
                if let held {
                    problem = giveBack(held)
                    givenBack = problem == nil
                } else {
                    problem = "display mode switch to Beats left no lease (\(reason)), so "
                        + "\(original) is not confirmed on the original control"
                }
                throw refusal("display mode switch to Beats did not settle (\(reason)); \(unread)")
            }
            guard let confirmed = display.read(), ControlBarDisplayMode.isBeatsMode(confirmed) else {
                problem = giveBack(lease)
                givenBack = problem == nil
                throw refusal("display mode switch to Beats was not confirmed by a readback; \(unread)")
            }
            let result: Result<T, Error>
            do { result = .success(try body()) } catch { result = .failure(error) }
            if let given = giveBack(lease) { problem = given } else { givenBack = true }
            return try result.get()
        }
    }

    /// Runs a cycle that needs the four-component playhead, with the control bar in Beats for the
    /// whole cycle, and gives the mode back. The playhead and marker cycles use it: none of their
    /// requests reads the tempo, which Beats does not show.
    ///
    /// Logic's default, Beats & Project, shows bar and beat only, which cannot name an exact origin,
    /// so every transport, marker and bar cycle refused there. In order: read the mode (unreadable:
    /// nothing starts); switch to Beats only when it is not Beats already and confirm by a second
    /// read that it took (not confirmed: nothing starts, and the switch is given back); capture a
    /// four-component origin with the strict parser (not captured: nothing starts); run the cycle,
    /// which puts the playhead back exactly and verifies it on every exit while the bar is still in
    /// Beats; then restore the mode and read it again. A mode that is not confirmed restored
    /// withholds the cycle's credit: the record is thrown away and the refusal says so.
    /// With no `positionDisplay` the cycle runs as it is and the display is left alone.
    private func withBeatsPositionDisplay(
        _ session: QualificationSubprocessSession,
        nextID: inout Int,
        cycle: (Int) throws -> (record: QualificationMutationRestoreRecord, nextID: Int)
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        try withPositionDisplay(session, nextID: &nextID) { id, beats in
            guard let beats else { return try cycle(id) }
            return try beats.hold(unread: "nothing is started") {
                var id = id
                try awaitFourComponentOrigin(session, nextID: &id)
                return try cycle(id)
            }
        }
    }

    /// Reads the original display mode, hands the cycle a `BeatsPositionHold` for the reads that
    /// need Beats, and verifies the mode after the cycle. The transport cycles hold Beats only for
    /// the exact position reads: their requests and motion reads run in the original mode, which
    /// shows the tempo. The product's pause (and play from a paused start) sizes its stillness gap
    /// from that tempo and refuses without it, so a pause sent in Beats was refused on the real
    /// Logic (PR 1625 native run). A mode that is not confirmed given back after any hold, or not
    /// read as the original after the cycle by the popup and the checked menu item, withholds the
    /// cycle's credit. With no `positionDisplay` the cycle gets no hold and the display is left alone.
    private func withPositionDisplay(
        _ session: QualificationSubprocessSession,
        nextID: inout Int,
        requiresStationaryStart: Bool = false,
        recovery: TransportRecoveryWitness? = nil,
        cycle: (Int, BeatsPositionHold?) throws -> (record: QualificationMutationRestoreRecord, nextID: Int)
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        guard let display = positionDisplay else { return try cycle(nextID, nil) }
        func refusal(_ detail: String) -> QualificationTransportError {
            .protocolViolation("phase_b.display_mode: \(detail)")
        }
        // A transport recipe cannot put back the exact origin of a start that is moving, so it
        // refuses first: before the display mode is read or switched and before any command.
        if requiresStationaryStart {
            let start = try observedTransportMotion(
                session, nextID: &nextID, phase: "phase_b.display_mode_start")
            guard start.motion != .moving else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.display_mode: playback is moving at the start, so the exact playhead "
                        + "origin cannot be put back; nothing is changed")
            }
        }
        guard let original = display.read(),
              !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw refusal("the control bar's display mode could not be read, so it could not be put "
                + "back; nothing is changed")
        }
        // The popup's title and the menu's checked item are two readings of one setting. When they
        // differ the original is not known, and nothing is guessed: nothing has been changed yet.
        let checked = display.readChecked()
        guard checked == original else {
            throw refusal("the control bar's popup reads \(original) but its checked menu item "
                + "reads \(checked ?? "nothing"); the original display mode is not known, "
                + "so nothing is changed")
        }
        let beats = BeatsPositionHold(display: display, original: original)
        let outcome: Result<(record: QualificationMutationRestoreRecord, nextID: Int), Error>
        do {
            outcome = .success(try cycle(nextID, beats))
        } catch {
            outcome = .failure(error)
        }
        var problem = beats.problem
        if problem == nil, !beats.switches || (beats.switchAttempted && !beats.givenBack) {
            // Nothing was switched, or the switch was refused before anything changed, so nothing
            // is given back, and another party's change is not overwritten. The mode is still read again: a changed or unreadable mode is no credit.
            if let now = display.read() {
                if now != original { problem = "display mode reads \(now) after the cycle, expected \(original)" }
            } else {
                problem = "display mode could not be read again after the cycle"
            }
        }
        // Immediately before credit: the popup's title was read above; the checked menu item is the
        // other reading of the same setting and must agree. A mismatch or an unreadable value is
        // not success.
        if problem == nil {
            if let checked = display.readChecked() {
                if checked != original {
                    problem = "display mode's checked menu item reads \(checked) after the cycle, expected \(original)"
                }
            } else {
                problem = "display mode's checked menu item could not be read after the cycle"
            }
        }
        // The one enforcement point for the display mode. Every cycle that can switch the bar (the
        // marker, playhead and transport cycles) ends here, so a switch that was attempted and
        // whose original mode is not confirmed back is decided here and nowhere else: the drive
        // writes nothing more (`holdWrites`), whichever way this error is caught or swallowed by
        // the cycle's caller, and `recoveryUnconfirmed` ends the drive.
        func displayModeUnconfirmed(_ detail: String) -> QualificationTransportError {
            session.holdWrites(displayModeUnconfirmed: detail)
            return .recoveryUnconfirmed(detail)
        }
        let unconfirmedAfterSwitch = beats.switchAttempted && problem != nil
        if let recovery, recovery.ran {
            recovery.recordMode(problem.map { .unconfirmed($0) }
                ?? .confirmed("\(original) read back by the popup and the checked menu item"))
            if case .failure(let error) = outcome {
                var detail = "\(error)"
                if case QualificationTransportError.recoveryUnconfirmed(let inner) = error { detail = inner }
                detail += "; display mode " + (problem.map { "unconfirmed (\($0))" }
                    ?? "confirmed (\(original) read back by the popup and the checked menu item)")
                if unconfirmedAfterSwitch { throw displayModeUnconfirmed(detail) }
                throw recovery.unconfirmed
                    ? QualificationTransportError.recoveryUnconfirmed(detail)
                    : QualificationTransportError.protocolViolation(detail)
            }
        }
        switch (outcome, problem) {
        case (.success(let cycleResult), nil):
            return cycleResult
        case (.success, let problem?):
            let detail = "\(problem); the cycle's credit is withheld"
            if unconfirmedAfterSwitch {
                throw displayModeUnconfirmed("phase_b.display_mode: \(detail)")
            }
            throw refusal(detail)
        case (.failure(let error), nil):
            throw error
        case (.failure(let error), let problem?):
            if unconfirmedAfterSwitch { throw displayModeUnconfirmed("\(error) | \(problem)") }
            throw QualificationTransportError.protocolViolation("\(error) | \(problem)")
        }
    }

    /// The control bar publishes all four components a moment after a switch to Beats
    /// (`ControlBarDisplayMode.positionComponentsTimeout`), so the position is read until the strict
    /// parser accepts it or that wait ends; nil when it never did. Nothing is written here.
    private func awaitFourComponentPosition(
        _ session: QualificationSubprocessSession, nextID: inout Int, phase: String
    ) throws -> String? {
        let deadline = Date().addingTimeInterval(ControlBarDisplayMode.positionComponentsTimeout)
        var attempts = 0
        while true {
            let read = try observedTransportPosition(session, id: nextID, phase: phase)
            nextID += read.spent
            if let position = Self.observedPlayheadPosition(read.raw) { return position }
            attempts += 1
            guard attempts < 40, Date() < deadline else { return nil }
            uiSettleSleep(ControlBarDisplayMode.positionComponentsPollInterval)
        }
    }

    /// The four-component origin a cycle starts from, read in Beats. Not read: nothing is moved.
    @discardableResult
    private func awaitFourComponentOrigin(
        _ session: QualificationSubprocessSession, nextID: inout Int
    ) throws -> String {
        if let origin = try awaitFourComponentPosition(
            session, nextID: &nextID, phase: "phase_b.display_mode_origin") {
            return origin
        }
        throw QualificationTransportError.protocolViolation(
            "phase_b.display_mode: the playhead position did not read in Beats with all four "
                + "components, so it could not be put back; nothing is moved")
    }

    /// Puts the playhead back at `observed` and reads it there. The reply is not the evidence —
    /// Logic 13 answers State B for a control bar that shows only bar and beat — the independent
    /// transport readback is. A recipe that moved the playhead owes this on every exit, or the
    /// next run starts from somewhere else.
    private func restorePlayhead(
        _ session: QualificationSubprocessSession,
        nextID: inout Int,
        to observed: String,
        phase: String
    ) -> (restored: Bool, summary: String) {
        guard let request = Self.gotoPositionRequest(for: observed) else {
            return (false, "playhead not restored: \(observed) is not a position goto_position can name")
        }
        do {
            let reply = try invoke(
                session, id: nextID, tool: "logic_transport", command: "goto_position",
                params: ["position": request], phase: phase, timeout: 30)
            nextID += 1
            // A refused or errored seek is a failed restore whatever the next read shows: the
            // playhead may have come back by itself, and that is not the restore working. The one
            // error reply that is not a refusal is the dialog's: submitted and closed, and then
            // only the dispatcher's own immediate read failed.
            let submittedUnread = reply.isError
                && Self.gotoPositionSubmittedButUnread(reply.text, requested: request)
            guard !reply.isError || submittedUnread, !Self.mutationSaysItFailed(reply.text) else {
                // The whole reply and where the playhead is now: a cut reply hid the branch that
                // refused in #1974, and the position after it was never read.
                let after = try? observedTransportPosition(session, id: nextID, phase: "\(phase)_after_refusal")
                nextID += after?.spent ?? 0
                return (false, "playhead restore refused: goto_position \(request) answered \(reply.text)"
                    + "; playhead after: \(after.flatMap { Self.observedPlayheadPosition($0.raw) } ?? "unread")")
            }
            var read = try observedTransportPosition(session, id: nextID, phase: "\(phase)_readback")
            nextID += read.spent
            var landed = Self.observedPlayheadPosition(read.raw)
            // That immediate read failed, so the next one may too while the control bar settles
            // after the dialog. Only an unreadable answer is read again; a mismatch is final.
            var rereads = 0
            while landed == nil, submittedUnread, rereads < 3 {
                rereads += 1
                uiSettleSleep(0.25)
                read = try observedTransportPosition(session, id: nextID, phase: "\(phase)_readback")
                nextID += read.spent
                landed = Self.observedPlayheadPosition(read.raw)
            }
            guard let now = landed else {
                return (false, "playhead position unreadable after goto_position \(request)")
            }
            return now == observed
                ? (true, "playhead back at \(observed)")
                : (false, "playhead at \(now) after goto_position \(request), expected \(observed)")
        } catch {
            return (false, "playhead restore to \(observed) failed: \(error)")
        }
    }

    private func playheadRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        cleanup: PhaseCCleanupWitness
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        let pre = try observedTransportPosition(session, id: readStep(), phase: "phase_b.pre_state")
        let preBar = try observedBar(of: pre.raw, phase: "phase_b.pre_state")
        guard let prePosition = Self.observedPlayheadPosition(pre.raw) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: the playhead position did not read, so it could not be put "
                    + "back; nothing is moved")
        }
        // Somewhere else in the arrangement, and never bar 0 — `goto_bar` counts from 1.
        let target = preBar > 4 ? preBar - 3 : preBar + 3
        // FROM THE MUTATION ON THE PLAYHEAD MAY HAVE MOVED, so every exit puts it back at the
        // exact position it read, verified — a refusal used to leave it where the write put it.
        var playheadOwed = true
        defer {
            if playheadOwed {
                var restoreID = nextID + 950
                cleanup.note(restorePlayhead(
                    session, nextID: &restoreID, to: prePosition, phase: "phase_b.playhead_restore").summary)
            }
        }
        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["bar": target], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        let after = try observedTransportPosition(session, id: readStep(), phase: "phase_b.readback")
        let afterBar = try observedBar(of: after.raw, phase: "phase_b.readback")
        guard afterBar == target else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: playhead is at bar \(afterBar), expected \(target)")
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["bar": preBar], phase: "phase_b.restore",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: \(spec.id.rawValue) refused the restore: "
                    + restore.text)
        }
        let restored = try observedTransportPosition(
            session, id: readStep(), phase: "phase_b.restore_readback")
        let restoredBar = try observedBar(of: restored.raw, phase: "phase_b.restore_readback")
        guard restoredBar == preBar else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: playhead is at bar \(restoredBar), expected \(preBar)")
        }
        // The operation's own inverse addresses a BAR, so it lands on the bar's first beat. The
        // record is about the bar; the playhead is then put back on the beat it was on.
        playheadOwed = false
        if Self.observedPlayheadPosition(restored.raw) != prePosition {
            let fix = restorePlayhead(
                session, nextID: &nextID, to: prePosition, phase: "phase_b.playhead_restore")
            guard fix.restored else {
                throw QualificationTransportError.protocolViolation("phase_b.playhead_restore: \(fix.summary)")
            }
        }
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// Complete observed musical position only: never append unobserved subdivision or ticks.
    static func recordedExactStepPosition(_ envelope: [String: Any]) -> String? {
        guard let data = envelope["data"] as? [String: Any],
              let fields = data["state"] as? [String: Any],
              fields["isPlaying"] as? Bool == false, fields["isRecording"] as? Bool == false,
              fields["observedCycleEnabled"] as? Bool == false,
              let raw = fields["positionReadback"] as? [String: Any],
              let bytes = try? JSONSerialization.data(withJSONObject: raw),
              let readback = try? JSONDecoder().decode(TransportPositionReadback.self, from: bytes)
        else { return nil }
        var state = TransportState()
        state.positionReadback = readback
        guard let complete = TransportDispatcher.completeObservedMusicalPosition(state),
              !complete.value.contains(":"), TransportDispatcher.isValidPositionString(complete.value)
        else { return nil }
        return complete.value
    }

    static func freshRecordedExactStepPosition(_ raw: String) -> String? {
        guard let bytes = raw.data(using: .utf8),
              QualificationReadbackFreshness.verdict(
                for: bytes, uri: "logic://transport/state",
                verification: .readbackRequired, deadline: .short
              ).isAdmissible,
              let envelope = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        else { return nil }
        return recordedExactStepPosition(envelope)
    }

    static func stepPosition(from position: String, direction: Int) -> String? {
        var components = position.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        // Off-boundary keyboard stepping snaps differently; its exact formula is not qualified.
        guard components.count == 4, components.dropFirst().allSatisfy({ $0 == "1" }),
              let bar = Int(components[0]) else { return nil }
        components[0] = String(bar + direction)
        let target = components.joined(separator: ".")
        return TransportDispatcher.isValidPositionString(target) ? target : nil
    }

    static func barBoundary(from position: String) -> String {
        String(position.split(separator: ".")[0]) + ".1.1.1"
    }

    static func verifiedPlayheadGotoReply(_ raw: String, expectedPosition: String) -> Bool {
        guard let bytes = raw.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return false }
        guard fields["state"] as? String == "A", fields["verified"] as? Bool == true,
              fields["write_attempted"] as? Bool != false,
              fields["unchanged"] as? Bool != true,
              !playheadStepWriteWasIndeterminate(raw)
        else { return false }
        if fields["write_attempted"] as? Bool == true { return true }

        let complete = Set(["bar", "beat", "subdivision", "tick"])
        guard fields["verification_source"] as? String == "transport_state",
              fields["requested"] as? String == expectedPosition,
              fields["observed"] as? String == expectedPosition,
              let observedBefore = fields["observed_before"] as? String,
              observedBefore != expectedPosition,
              TransportDispatcher.isValidPositionString(observedBefore),
              Set(fields["observed_before_position_components"] as? [String] ?? []) == complete,
              Set(fields["observed_position_components"] as? [String] ?? []) == complete,
              (fields["unobserved_position_components"] as? [String])?.isEmpty == true
        else { return false }
        return true
    }

    /// A matching post-read may be another actor's movement. Only a receipt that says this call
    /// attempted/delivered the step can acquire cleanup custody or persisted qualification credit.
    static func playheadStepMutationWasAttempted(_ raw: String) -> Bool {
        guard let bytes = raw.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              fields["state"] as? String != "C",
              fields["success"] as? Bool != false,
              fields["write_attempted"] as? Bool != false,
              fields["unchanged"] as? Bool != true,
              !playheadStepWriteWasIndeterminate(raw)
        else { return false }
        return fields["write_attempted"] as? Bool == true || fields["sent"] as? Bool == true
    }

    /// A coincident landing cannot qualify input whose own target was explicitly unknown.
    static func playheadStepWriteWasIndeterminate(_ raw: String) -> Bool {
        guard let bytes = raw.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return true }
        return fields["fallback_unsafe"] as? Bool == true
            || fields["write_attempted_indeterminate"] as? Bool == true
            || fields["dialog_input_target"] as? String == "unknown"
            || ["fallback_unsafe", "write_attempted_indeterminate", "dialog_input_target"]
                .contains(fields["verification_withheld"] as? String ?? "")
    }

    /// Independent project-reference bookends and a fresh full position precede each dependent write.
    private func playheadStepRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        direction: Int
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        var ownedStagedPosition: String?
        func step() -> Int { defer { nextID += 1 }; return nextID }
        func project(_ phase: String) throws -> (ref: String, path: String) {
            let bytes = try resourceReadback(session, id: step(), uri: "logic://project/info", phase: phase)
            guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let data = envelope["data"] as? [String: Any],
                  let ref = data["project_ref"] as? String, ref.hasPrefix("prj_"),
                  let path = data["filePath"] as? String, !path.isEmpty,
                  envelope["identity_source"] as? String == "current_document_project_file",
                  let fetched = envelope["identity_fetched_at"] as? String,
                  let date = ISO8601DateFormatter.cacheFormatter.date(from: fetched),
                  Date().timeIntervalSince(date) >= 0, Date().timeIntervalSince(date) <= spec.deadline.seconds,
                  QualificationReadbackFreshness.verdict(for: bytes, uri: "logic://project/info",
                    verification: .readbackRequired, deadline: spec.deadline).isAdmissible
            else { throw QualificationTransportError.protocolViolation("\(phase): current project identity unavailable") }
            return (ref, path)
        }
        func read(_ phase: String, expectedProject: (ref: String, path: String)? = nil) throws
            -> (raw: String, position: String, project: (ref: String, path: String)) {
            // A failed deciding read cannot renew an earlier precondition's inverse authority.
            ownedStagedPosition = nil
            _ = try? invoke(session, id: step(), tool: "logic_system", command: "refresh_cache",
                params: [:], phase: "\(phase).refresh")
            let before = try project("\(phase).project_before")
            if let expectedProject, before != expectedProject {
                throw QualificationTransportError.protocolViolation("\(phase): project changed; dependent write withheld")
            }
            let bytes = try resourceReadback(session, id: step(), uri: "logic://transport/state", phase: phase)
            guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  envelope["unverified"] as? Bool != true,
                  QualificationReadbackFreshness.verdict(for: bytes, uri: "logic://transport/state",
                    verification: .readbackRequired, deadline: spec.deadline).isAdmissible,
                  let position = Self.recordedExactStepPosition(envelope)
            else { throw QualificationTransportError.protocolViolation("\(phase): fresh stopped full position unavailable") }
            let after = try project("\(phase).project_after")
            guard before == after else {
                throw QualificationTransportError.protocolViolation("\(phase): project changed during read; dependent write withheld")
            }
            return (String(decoding: bytes, as: UTF8.self), position, after)
        }
        let pre = try read("phase_b.pre_state")
        let boundary = Self.barBoundary(from: pre.position)
        guard let target = Self.stepPosition(from: boundary, direction: direction) else {
            throw QualificationTransportError.protocolViolation("phase_b.pre_state: current bar's step leaves the supported range; staging withheld")
        }
        var stageWrite: String?
        var stageReading: String?
        do {
            if pre.position != boundary {
                let stage = try invoke(session, id: step(), tool: "logic_transport", command: "goto_position",
                    params: ["position": boundary], phase: "phase_b.stage", timeout: spec.deadline.seconds + 5)
                guard !stage.isError, Self.verifiedPlayheadGotoReply(stage.text, expectedPosition: boundary) else {
                    throw QualificationTransportError.protocolViolation("phase_b.stage: exact boundary staging was not verified A")
                }
                let staged = try read("phase_b.stage_readback", expectedProject: pre.project)
                guard staged.position == boundary else {
                    throw QualificationTransportError.protocolViolation("phase_b.stage_readback: boundary was not observed")
                }
                stageWrite = stage.text; stageReading = staged.raw
                ownedStagedPosition = boundary
            }
            // Dispatch can throw without telling us whether the step was issued. Retire the
            // staged inverse before crossing that boundary, not only after parsing a reply.
            ownedStagedPosition = nil
            let mutation = try invoke(session, id: step(), tool: spec.tool.rawValue, command: spec.command,
                params: [:], phase: "phase_b.mutation", timeout: spec.deadline.seconds + 5)
            if stageWrite != nil,
               !Self.playheadStepWriteWasIndeterminate(mutation.text),
               let bytes = mutation.text.data(using: .utf8),
               let reply = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               (reply["write_attempted"] as? Bool == false
                    || reply["unchanged"] as? Bool == true) {
                let current = try read("phase_b.refused_step_readback", expectedProject: pre.project)
                if current.position == boundary { ownedStagedPosition = boundary }
            }
            guard !Self.mutationSaysItFailed(mutation.text),
                  Self.playheadStepMutationWasAttempted(mutation.text) else {
                throw QualificationTransportError.protocolViolation("phase_b.mutation: step refused")
            }
            let after = try read("phase_b.readback", expectedProject: pre.project)
            if after.position == target {
                ownedStagedPosition = target
            } else if stageWrite != nil, after.position == boundary {
                ownedStagedPosition = after.position
            }
            guard after.position == target else {
                throw QualificationTransportError.protocolViolation("phase_b.readback: exact directional step mismatch")
            }
            let lastOwned = ownedStagedPosition
            ownedStagedPosition = nil
            let restore = try invoke(session, id: step(), tool: "logic_transport", command: "goto_position",
                params: ["position": pre.position], phase: "phase_b.restore", timeout: spec.deadline.seconds + 5)
            if Self.mutationSaysItFailed(restore.text),
               !Self.playheadStepWriteWasIndeterminate(restore.text),
               let bytes = restore.text.data(using: .utf8),
               let reply = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               reply["write_attempted"] as? Bool == false {
                ownedStagedPosition = lastOwned
            }
            guard !restore.isError, !Self.mutationSaysItFailed(restore.text),
                  Self.verifiedPlayheadGotoReply(restore.text, expectedPosition: pre.position) else {
                throw QualificationTransportError.protocolViolation("phase_b.restore: exact position restore refused or unverified")
            }
            let restored = try read("phase_b.restore_readback", expectedProject: pre.project)
            guard restored.position == pre.position else {
                throw QualificationTransportError.protocolViolation("phase_b.restore_readback: exact position was not restored")
            }
            return (.init(operationID: spec.id.rawValue, preState: pre.raw, mutation: mutation.text,
                readback: after.raw, restore: restore.text, restoreReadback: restored.raw,
                stagingMutation: stageWrite, stagingReadback: stageReading), nextID)
        } catch {
            guard let owned = ownedStagedPosition else { throw error }
            let cause = String(describing: error)
            do {
                let current = try read("phase_b.cleanup_pre_state", expectedProject: pre.project)
                guard current.position == owned else {
                    throw QualificationTransportError.protocolViolation("staged cleanup withheld: position no longer owned")
                }
                let cleanup = try invoke(session, id: step(), tool: "logic_transport", command: "goto_position",
                    params: ["position": pre.position], phase: "phase_b.cleanup", timeout: spec.deadline.seconds + 5)
                guard !cleanup.isError,
                      Self.verifiedPlayheadGotoReply(cleanup.text, expectedPosition: pre.position) else {
                    throw QualificationTransportError.protocolViolation("staged cleanup was not verified A")
                }
                let restored = try read("phase_b.cleanup_readback", expectedProject: pre.project)
                guard restored.position == pre.position else {
                    throw QualificationTransportError.protocolViolation("staged cleanup did not restore original position")
                }
            } catch {
                throw QualificationTransportError.protocolViolation(cause + " | " + String(describing: error))
            }
            throw QualificationTransportError.protocolViolation(cause + " | staged cleanup independently restored original position")
        }
    }

    private func observedTransportPosition(
        _ session: QualificationSubprocessSession,
        id: Int,
        phase: String
    ) throws -> (raw: String, spent: Int) {
        _ = try? invoke(
            session, id: id, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "\(phase).refresh")
        let data = try resourceReadback(
            session, id: id + 1, uri: "logic://transport/state", phase: phase)
        return (String(decoding: data, as: UTF8.self), 2)
    }

    /// #373 Phase B for a STRING field on a track — `tracks.rename` today.
    ///
    /// The probe name is deliberately unlikely and the restore writes the original back verbatim,
    /// so a failure between the two leaves a track called `qualification_phase_b_probe` rather
    /// than a plausible-looking wrong name. A cycle that renames and cannot put it back should be
    /// obvious in the project, not camouflaged.
    private func trackStringRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        readbackField: String
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }
        let probeValue = "qualification_phase_b_probe"

        // The track written is the selected one, read back from Logic: a write acts only on the
        // selected track on Logic 13. The identity guards below stay bound to its `track_ref`.
        let target = try selectedTrackTarget(
            session, id: nextID, phase: "phase_b.target_selection")
        nextID += target.spent
        let trackIndex = target.index

        let pre = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: readbackField,
            phase: "phase_b.pre_state")
        guard pre.value != probeValue else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: the track already carries the probe value — an earlier run "
                    + "left it behind and this cycle cannot tell a move from a no-op")
        }
        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["target_ref": pre.trackRef, readbackField: probeValue], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        var needsRestore = true
        var nameCustodyLost = false
        defer {
            if needsRestore && !nameCustodyLost {
                var cleanupID = nextID + 900
                for _ in 0..<4 {
                    guard let current = try? observedTrackString(
                        session, id: cleanupID, trackIndex: trackIndex, field: readbackField,
                        phase: "phase_b.cleanup_preflight"),
                        current.trackRef == pre.trackRef, current.value == probeValue else { break }
                    cleanupID += 2
                    guard let cleanup = try? invoke(
                        session, id: cleanupID, tool: spec.tool.rawValue, command: spec.command,
                        params: ["target_ref": pre.trackRef, readbackField: pre.value], phase: "phase_b.cleanup",
                        timeout: spec.deadline.seconds + 5) else { break }
                    cleanupID += 1
                    if let delay = Self.cleanupGateReclaimDelay(cleanup) {
                        cleanupSleep(delay)
                        continue
                    }
                    guard let seen = try? observedTrackString(
                        session, id: cleanupID, trackIndex: trackIndex, field: readbackField,
                        phase: "phase_b.cleanup_readback") else { break }
                    cleanupID += 2
                    guard seen.trackRef == pre.trackRef else { break }
                    if seen.value == pre.value { break }
                }
            }
        }
        nameCustodyLost = true
        let after = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: readbackField,
            phase: "phase_b.readback")
        guard after.trackRef == pre.trackRef else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: track identity changed; inverse and cleanup withheld")
        }
        nameCustodyLost = false
        guard after.value == probeValue else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: \(readbackField) is \(after.value), expected the probe value")
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["target_ref": pre.trackRef, readbackField: pre.value], phase: "phase_b.restore",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: \(spec.id.rawValue) refused the restore: "
                    + restore.text)
        }
        nameCustodyLost = true
        let restored = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: readbackField,
            phase: "phase_b.restore_readback")
        guard restored.trackRef == pre.trackRef else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: track identity changed; cleanup withheld")
        }
        nameCustodyLost = false
        guard restored.value == pre.value else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: \(readbackField) is \(restored.value), expected "
                    + "\(pre.value)")
        }
        needsRestore = false
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    private func observedTrackString(
        _ session: QualificationSubprocessSession,
        id: Int,
        trackIndex: Int,
        field: String,
        phase: String
    ) throws -> (value: String, trackRef: String, raw: String) {
        _ = try? invoke(
            session, id: id, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "\(phase).refresh")
        let data = try resourceReadback(session, id: id + 1, uri: "logic://tracks", phase: phase)
        let raw = String(decoding: data, as: UTF8.self)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [[String: Any]],
              trackIndex < rows.count,
              let value = rows[trackIndex][field] as? String,
              let trackRef = rows[trackIndex]["track_ref"] as? String, !trackRef.isEmpty,
              rows.filter({ $0["track_ref"] as? String == trackRef }).count == 1 else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://tracks did not report \(field) and a unique track_ref for track \(trackIndex)")
        }
        return (value, trackRef, raw)
    }

    /// Which half of the undo stack a `historyRestoreCycle` run is exercising.
    enum HistoryDirection: Sendable {
        case undo
        case redo
    }

    /// #373 Phase B for `edit.undo` and `edit.redo`.
    ///
    /// `logic://tracks` is read independently of the operation, which judges itself by its own reading of
    /// the tracks, the Mixer strips and the regions.
    ///
    /// The cycle manufactures its own undoable edit rather than undoing whatever the operator did
    /// last. Pressing undo against an unknown stack top is not a qualification; it is an edit to
    /// somebody else's project whose effect this recipe could not even name.
    private func historyRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        direction: HistoryDirection
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        let probeName = "qualification_phase_b_probe"
        var nextID = id
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        // The staged edit is a rename of the SELECTED track, read back from Logic: a track write
        // acts only on the selected track on Logic 13, so a fixed row was never renamed and the
        // edit this cycle meant to stage was not on the undo stack.
        let target = try selectedTrackTarget(
            session, id: nextID, phase: "phase_b.target_selection")
        nextID += target.spent
        let trackIndex = target.index

        let original = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: "name",
            phase: "phase_b.stage_precondition")
        guard original.value != probeName else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage_precondition: track \(trackIndex) is already called \(probeName) "
                    + "— an earlier run left it, and this cycle cannot tell its own edit from that "
                    + "one")
        }
        // Arm the exact-reference cleanup BEFORE staging. The server can apply the rename and then
        // return an operation-timeout response, or the client can reach its own deadline before the
        // response arrives. In either case the first throwing exit is already past the write even
        // though this function has not received a successful reply yet.
        //
        // The cleanup preflight distinguishes a refused zero-write request from that late write:
        // the original value needs no action, while only this cycle's probe value may be restored.
        // It never guesses through a changed reference or a third-party value.
        let nameNeedsRestoring = true
        var nameCustodyLost = false
        defer {
            if nameNeedsRestoring && !nameCustodyLost {
                var cleanupID = nextID + 900
                for _ in 0..<4 {
                    guard let seen = try? observedTrackString(
                        session, id: cleanupID, trackIndex: trackIndex, field: "name",
                        phase: "phase_b.cleanup_readback") else { break }
                    cleanupID += 2
                    guard seen.trackRef == original.trackRef else { break }
                    if seen.value == original.value { break }
                    guard seen.value == probeName else { break }
                    guard let cleanup = try? invoke(
                        session, id: cleanupID, tool: "logic_tracks", command: "rename",
                        params: ["target_ref": original.trackRef, "name": original.value],
                        phase: "phase_b.cleanup",
                        timeout: spec.deadline.seconds + 5) else { break }
                    cleanupID += 1
                    if let delay = Self.cleanupGateReclaimDelay(cleanup) {
                        cleanupSleep(delay)
                    }
                }
            }
        }
        let staged = try invoke(
            session, id: step(), tool: "logic_tracks", command: "rename",
            params: ["target_ref": original.trackRef, "name": probeName], phase: "phase_b.stage",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(staged.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage: rename refused, so there is no edit for \(spec.id.rawValue) to "
                    + "move over: " + staged.text)
        }
        nameCustodyLost = true
        let renamed = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: "name",
            phase: "phase_b.stage_readback")
        guard renamed.trackRef == original.trackRef else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage_readback: track identity changed; history and cleanup withheld")
        }
        nameCustodyLost = false
        guard renamed.value == probeName else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage_readback: track \(trackIndex) reads \(renamed.value), so the edit "
                    + "this cycle meant to stage is not on the stack")
        }
        if direction == .redo {
            // `redo` needs something to redo, so the staged edit is undone FIRST. That undo is
            // arrangement, not evidence: it is not what the record reports on, and if it fails the
            // cycle refuses rather than reporting a redo that had nothing to move.
            _ = try invoke(
                session, id: step(), tool: spec.tool.rawValue, command: "undo", params: [:],
                phase: "phase_b.stage_undo")
            nameCustodyLost = true
            let reverted = try observedTrackString(
                session, id: readStep(), trackIndex: trackIndex, field: "name",
                phase: "phase_b.stage_undo_readback")
            guard reverted.trackRef == original.trackRef else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.stage_undo_readback: track identity changed; history and cleanup withheld")
            }
            nameCustodyLost = false
            guard reverted.value == original.value else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.stage_undo_readback: track \(trackIndex) reads \(reverted.value), "
                        + "so there is nothing for redo to move forward to")
            }
        }

        let expectedAfter = direction == .undo ? original.value : probeName
        let expectedRestored = direction == .undo ? probeName : original.value
        let restoreCommand = direction == .undo ? "redo" : "undo"

        nameCustodyLost = true
        let pre = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: "name",
            phase: "phase_b.pre_state")
        guard pre.trackRef == original.trackRef else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: track identity changed; history and cleanup withheld")
        }
        nameCustodyLost = false
        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command, params: [:],
            phase: "phase_b.mutation", timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        nameCustodyLost = true
        let after = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: "name",
            phase: "phase_b.readback")
        guard after.trackRef == original.trackRef else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: track identity changed; inverse and cleanup withheld")
        }
        nameCustodyLost = false
        guard after.value == expectedAfter else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: track \(trackIndex) reads \(after.value), expected "
                    + "\(expectedAfter)")
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: restoreCommand, params: [:],
            phase: "phase_b.restore")
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: \(restoreCommand) refused the restore: "
                    + restore.text)
        }
        nameCustodyLost = true
        let restored = try observedTrackString(
            session, id: readStep(), trackIndex: trackIndex, field: "name",
            phase: "phase_b.restore_readback")
        guard restored.trackRef == original.trackRef else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: track identity changed; cleanup withheld")
        }
        nameCustodyLost = false
        guard restored.value == expectedRestored else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: track \(trackIndex) reads \(restored.value), expected "
                    + "\(expectedRestored)")
        }
        // The cycle is closed and the track may still be called `probeName` — for `undo` the
        // restore is a redo, which puts the staged name back. The cleanup below is what returns the
        // fixture, and the flag stays set so it runs.
        _ = nameNeedsRestoring
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// #373 Phase B for a PARAMETERLESS toggle, where the same call is both the mutation and the
    /// restore.
    ///
    /// `transport.toggle_cycle` takes nothing and flips a flag, so unlike `tracks.mute` there is no
    /// value to ask for — the second call is what puts it back. That makes the restore assertion
    /// carry more weight here, not less: if the operation is not idempotent in the way its name
    /// claims, the flag ends up somewhere other than where it started and the cycle refuses.
    private func parameterlessToggleRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        readbackField: String
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        let pre = try observedTransportFlag(
            session, id: readStep(), field: readbackField, phase: "phase_b.pre_state", deadline: spec.deadline)
        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: [:], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        let after = try observedTransportFlag(
            session, id: readStep(), field: readbackField, phase: "phase_b.readback", deadline: spec.deadline)
        guard after.value == !pre.value else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: \(readbackField) is \(after.value), expected \(!pre.value)")
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: [:], phase: "phase_b.restore",
            timeout: spec.deadline.seconds + 5)
        guard restore.isError == false else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: \(spec.id.rawValue) refused the second call")
        }
        let restored = try observedTransportFlag(
            session, id: readStep(), field: readbackField, phase: "phase_b.restore_readback", deadline: spec.deadline)
        guard restored.value == pre.value else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: \(readbackField) is \(restored.value), expected "
                    + "\(pre.value) — the second call did not put it back")
        }
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    private func observedTransportFlag(
        _ session: QualificationSubprocessSession,
        id: Int,
        field: String,
        phase: String,
        deadline: DeadlineClass
    ) throws -> (value: Bool, raw: String) {
        _ = try? invoke(
            session, id: id, tool: "logic_system", command: "refresh_cache",
            params: [:], phase: "\(phase).refresh")
        let data = try resourceReadback(
            session, id: id + 1, uri: "logic://transport/state", phase: phase)
        let raw = String(decoding: data, as: UTF8.self)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = object["data"] as? [String: Any],
              let state = payload["state"] as? [String: Any],
              let value = state[field] as? Bool else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://transport/state did not report \(field)")
        }
        // A current observation is required before staging or reversing a toggle,
        // even when the operation's ordinary verification policy is best effort.
        let freshness = QualificationReadbackFreshness.verdict(
            for: data, uri: "logic://transport/state", verification: .readbackRequired, deadline: deadline)
        guard object["unverified"] as? Bool != true, freshness.isAdmissible else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): transport flag observation refused: \(freshness.refusalReason ?? "readback_unverified")")
        }
        return (value, raw)
    }

    /// Parameterless transport toggles and the transport-state flag each one flips.
    ///
    /// `transport.record` is deliberately ABSENT. It reaches State A and moves `isRecording`, so it
    /// would qualify — and it also records into the project, which makes its restore an undo of a
    /// region rather than a second toggle. That belongs to the destructive phase with a disposable
    /// fixture, not here, and adding it would have bought a passing count at the price of editing
    /// the project this recipe is supposed to leave alone.
    static let parameterlessToggleField: [OperationID: String] = [
        .transportToggleCycle: "isCycleEnabled",
        .transportToggleMetronome: "isMetronomeEnabled",
        .transportToggleCountIn: "isCountInEnabled",
        .transportToggleAutopunch: "isAutopunchEnabled",
    ]

    // MARK: - Verifier-owned support-bundle artifact

    private struct OwnedSupportBundleFile: Equatable {
        let name: String
        let sha256: String
    }

    private struct OwnedSupportBundleReadback {
        let raw: String
        let identity: SecureFD.Identity
    }

    /// #373 Phase B for `system.export_support_bundle`. The verifier chooses an absent UUID leaf
    /// in the product's diagnostics root, drives the real operation, reads every published file
    /// no-follow, checks its digest, and descriptor-deletes only that owned leaf.
    private func supportBundleArtifactRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        let leaf = "qualification-\(UUID().uuidString.lowercased())"
        let target = supportBundleRoot()
            .appendingPathComponent(leaf, isDirectory: true)
            .standardizedFileURL
        let pre = try Self.ownedSupportBundleAbsenceObservation(at: target)
        // Arm cleanup before the request. A timeout or malformed/lost response says nothing about
        // whether the operation created its UUID directory, and every target at this path is ours
        // because the exact leaf was observed absent immediately above.
        var cleanupIdentity: SecureFD.Identity?
        do {
            let mutation: (text: String, isError: Bool)
            do {
                mutation = try invoke(
                    session, id: id, tool: spec.tool.rawValue, command: spec.command,
                    params: ["dir": leaf], phase: "phase_b.mutation",
                    timeout: spec.deadline.seconds + 5)
            } catch {
                throw supportBundleFailureAfterQuiescing(
                    session, at: target, expectedIdentity: cleanupIdentity,
                    cause: String(describing: error))
            }
            // Acquire identity before trusting the response manifest, so malformed or incomplete
            // success replies cannot strand verifier-owned diagnostics.
            cleanupIdentity = try? Self.ownedSupportBundleIdentity(at: target)
            let response = mutation.text.data(using: .utf8).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            if mutation.isError, response?["error"] as? String == "operation_timeout" {
                throw supportBundleFailureAfterQuiescing(
                    session, at: target, expectedIdentity: cleanupIdentity,
                    cause: "phase_b.mutation: operation_timeout")
            }
            guard !mutation.isError,
                  let response,
                  response["state"] as? String == "A",
                  response["bundle_path"] as? String == target.path else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.mutation: system.export_support_bundle did not publish the owned path")
            }

            guard let rows = response["files"] as? [[String: Any]], !rows.isEmpty else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: support-bundle response has no file manifest")
            }
            var expected: [OwnedSupportBundleFile] = []
            var names = Set<String>()
            for row in rows {
                guard let name = row["name"] as? String,
                      (try? SecureFD.validateComponent(name)) != nil,
                      names.insert(name).inserted,
                      let digest = row["sha256"] as? String,
                      digest.count == 64,
                      digest.utf8.allSatisfy({
                          (48...57).contains($0) || (97...102).contains($0)
                      }) else {
                    throw QualificationTransportError.protocolViolation(
                        "phase_b.readback: malformed support-bundle manifest")
                }
                expected.append(.init(name: name, sha256: digest))
            }
            guard names == Set(SupportBundleBuilder.fileNames) else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: support-bundle manifest is not the exact product file set")
            }

            let after = try Self.verifiedOwnedSupportBundleReadback(
                at: target, expected: expected, expectedIdentity: cleanupIdentity)
            cleanupIdentity = after.identity
            let restore = try supportBundleRemover(target, after.identity)
            cleanupIdentity = nil
            let restored = try Self.ownedSupportBundleAbsenceObservation(at: target)
            return (
                QualificationMutationRestoreRecord(
                    operationID: spec.id.rawValue,
                    preState: pre,
                    mutation: mutation.text,
                    readback: after.raw,
                    restore: restore,
                    restoreReadback: restored
                ),
                id + 1
            )
        } catch let error as QualificationTransportError where error.requiresDriveAbort {
            throw error
        } catch {
            let cleanup = cleanupOwnedSupportBundleAfterFailure(
                at: target, expectedIdentity: cleanupIdentity)
            throw QualificationTransportError.protocolViolation(
                "\(error) | owned support-bundle cleanup \(cleanup)")
        }
    }

    /// A timeout or missing transport reply does not mean the server-side write stopped. End the
    /// exact candidate process first, then reacquire and remove only the UUID leaf this verifier
    /// observed absent before dispatch. No bounded absence poll can prove that an orphaned task
    /// will not publish after the poll ends.
    private func supportBundleFailureAfterQuiescing(
        _ session: QualificationSubprocessSession,
        at target: URL,
        expectedIdentity: SecureFD.Identity?,
        cause: String
    ) -> QualificationTransportError {
        do {
            let outcome = try supportBundleQuiescer(session)
            let cleanup = cleanupOwnedSupportBundleAfterFailure(
                at: target, expectedIdentity: expectedIdentity)
            return .supportBundleOutcomeQuiesced(
                "\(cause) | candidate_process_quiesced(status=\(outcome.status),forced=\(outcome.forced))"
                    + " | owned support-bundle cleanup \(cleanup)")
        } catch {
            return .supportBundleOutcomeUncertain(
                "\(cause) | candidate_process_quiescence_failed(\(error))"
                    + " | owned support-bundle cleanup cleanup_withheld(candidate_not_quiesced)"
                    + "; residual=present_or_unverified")
        }
    }

    private func cleanupOwnedSupportBundleAfterFailure(
        at target: URL,
        expectedIdentity: SecureFD.Identity?
    ) -> String {
        let identity: SecureFD.Identity
        if let expectedIdentity {
            identity = expectedIdentity
        } else {
            do {
                identity = try Self.ownedSupportBundleIdentity(at: target)
            } catch {
                if (try? Self.ownedSupportBundleAbsenceObservation(at: target)) != nil {
                    return "absent_verified"
                }
                return "failed: identity_unavailable(\(error)); residual=present_or_unverified"
            }
        }
        do {
            _ = try supportBundleRemover(target, identity)
            _ = try Self.ownedSupportBundleAbsenceObservation(at: target)
            return "removed_and_absence_verified"
        } catch {
            let residual = (try? Self.ownedSupportBundleAbsenceObservation(at: target)) != nil
                ? "absent"
                : "present_or_unverified"
            return "failed: \(error); residual=\(residual)"
        }
    }

    private static func ownedSupportBundleEnvelope(
        path: String,
        exists: Bool,
        files: [OwnedSupportBundleFile] = []
    ) throws -> String {
        let object: [String: Any] = [
            "source": "host_filesystem",
            "readable": true,
            "ax_occluded": false,
            "verified_empty": false,
            "cache_age_sec": 0,
            "data": [
                "path": path,
                "exists": exists,
                "manifest_verified": exists,
                "files": files.sorted { $0.name < $1.name }.map {
                    ["name": $0.name, "sha256": $0.sha256]
                },
            ] as [String: Any],
        ]
        return String(decoding: try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func ownedSupportBundleAbsenceObservation(at target: URL) throws -> String {
        var state = stat()
        let status = target.path.withCString { lstat($0, &state) }
        let observedErrno = errno
        guard status == -1, observedErrno == ENOENT else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: verifier-owned support-bundle target already exists")
        }
        return try ownedSupportBundleEnvelope(path: target.path, exists: false)
    }

    private static func ownedSupportBundleIdentity(at target: URL) throws -> SecureFD.Identity {
        let opened = try SecureFD.openTrustedBase(for: target)
        defer { close(opened.baseFD) }
        let bundle = try SecureFD.walkVerified(baseFD: opened.baseFD, opened.relative)
        defer { close(bundle.fd) }
        guard let identity = bundle.ids.last else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: support-bundle identity unavailable")
        }
        return identity
    }

    private static func verifiedOwnedSupportBundleReadback(
        at target: URL,
        expected: [OwnedSupportBundleFile],
        expectedIdentity: SecureFD.Identity?
    ) throws -> OwnedSupportBundleReadback {
        let opened = try SecureFD.openTrustedBase(for: target)
        defer { close(opened.baseFD) }
        guard let leaf = opened.relative.last else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: owned support-bundle path has no leaf")
        }
        let parent = try SecureFD.walkVerified(
            baseFD: opened.baseFD, Array(opened.relative.dropLast()))
        defer { close(parent.fd) }
        let bundle = try SecureFD.walkVerified(
            baseFD: opened.baseFD, opened.relative)
        defer { close(bundle.fd) }
        guard let identity = bundle.ids.last else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: support-bundle identity unavailable")
        }
        if let expectedIdentity, !SecureFD.sameIdentity(identity, expectedIdentity) {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: owned support-bundle identity changed before verification")
        }

        let actualNames = try ownedRegularFileNames(in: bundle.fd)
        let expectedNames = Set(expected.map(\.name))
        guard actualNames == expectedNames,
              expectedNames == Set(SupportBundleBuilder.fileNames) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: support-bundle contents differ from the manifest")
        }
        for file in expected {
            let fd = try SecureFD.openRead(parentFD: bundle.fd, name: file.name)
            let data: Data
            do {
                data = try readOwnedRegularFile(fd, name: file.name)
            } catch {
                close(fd)
                throw error
            }
            close(fd)
            guard SupportBundleBuilder.sha256(data) == file.sha256 else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: support-bundle digest mismatch for \(file.name)")
            }
        }

        var named = stat()
        guard leaf.withCString({
            fstatat(parent.fd, $0, &named, AT_SYMLINK_NOFOLLOW)
        }) == 0,
        named.st_dev == identity.dev, named.st_ino == identity.ino else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: owned support-bundle identity changed during verification")
        }
        return OwnedSupportBundleReadback(
            raw: try ownedSupportBundleEnvelope(
                path: target.path, exists: true, files: expected),
            identity: identity
        )
    }

    private static func ownedRegularFileNames(in directoryFD: Int32) throws -> Set<String> {
        let duplicate = fcntl(directoryFD, F_DUPFD_CLOEXEC, 0)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { close(duplicate) }
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: support-bundle directory cannot be enumerated")
        }
        defer { closedir(directory) }
        var names = Set<String>()
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            try SecureFD.validateComponent(name)
            var state = stat()
            guard name.withCString({
                fstatat(directoryFD, $0, &state, AT_SYMLINK_NOFOLLOW)
            }) == 0,
            (state.st_mode & S_IFMT) == S_IFREG,
            state.st_nlink == 1,
            names.insert(name).inserted else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: support-bundle contains a non-exclusive regular file")
            }
            errno = 0
        }
        guard errno == 0 else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: support-bundle enumeration failed")
        }
        return names
    }

    private static func readOwnedRegularFile(
        _ fd: Int32,
        name: String,
        limit: Int = 16 * 1024 * 1024
    ) throws -> Data {
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if count == 0 { return output }
            if count < 0 {
                if errno == EINTR { continue }
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: support-bundle file read failed for \(name)")
            }
            guard output.count <= limit - count else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: support-bundle file exceeds the verifier limit")
            }
            output.append(buffer, count: count)
        }
    }

    private static func removeOwnedSupportBundle(
        at target: URL,
        expectedIdentity: SecureFD.Identity
    ) throws -> String {
        let opened = try SecureFD.openTrustedBase(for: target)
        defer { close(opened.baseFD) }
        guard let leaf = opened.relative.last else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: owned support-bundle path has no leaf")
        }
        let parent = try SecureFD.walkVerified(
            baseFD: opened.baseFD, Array(opened.relative.dropLast()))
        defer { close(parent.fd) }
        var before = stat()
        guard leaf.withCString({
            fstatat(parent.fd, $0, &before, AT_SYMLINK_NOFOLLOW)
        }) == 0,
        before.st_dev == expectedIdentity.dev,
        before.st_ino == expectedIdentity.ino else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: owned support-bundle identity changed; cleanup withheld")
        }
        try SecureFD.teardownTree(parentFD: parent.fd, name: leaf)
        var after = stat()
        let status = leaf.withCString({
            fstatat(parent.fd, $0, &after, AT_SYMLINK_NOFOLLOW)
        })
        let observedErrno = errno
        guard status == -1, observedErrno == ENOENT else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: owned support-bundle still exists")
        }
        let receipt: [String: Any] = [
            "state": "A",
            "verified": true,
            "write_attempted": true,
            "operation": "host_filesystem.remove_owned_support_bundle",
            "path": target.path,
        ]
        return String(decoding: try JSONSerialization.data(
            withJSONObject: receipt, options: [.sortedKeys]), as: UTF8.self)
    }

    /// #373 Phase B for a CREATE, whose restore is a delete.
    ///
    /// The other machines move something that already exists and put it back. This one brings
    /// something into being and must remove it, which makes the restore the part that matters: a
    /// cycle that created a marker and left it behind would have changed the project while
    /// reporting success.
    private func markerCreateRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        cleanup: PhaseCCleanupWitness
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        let probeName = "qualification_phase_b_probe"
        let pre = try observedMarkerCount(
            session, id: nextID, settling: .read, phase: "phase_b.pre_state")
        guard markerIndex(named: probeName, in: pre.raw) == nil else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: a marker named \(probeName) is already in the project — an "
                    + "earlier run left it, and this cycle cannot tell its own marker from that one")
        }
        nextID += pre.spent
        let mutation = try invoke(
            session, id: nextID, tool: spec.tool.rawValue, command: spec.command,
            params: ["name": probeName], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        nextID += 1
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        // FROM HERE ON A MARKER EXISTS, so every exit has to remove it. Measured 2026-09-14: a run
        // whose cycle refused after the create left `qualification_phase_b_probe` in the project,
        // and the NEXT run's `create_marker` then refused because of it — one failure became a
        // permanent one, and the fixture needed manual cleaning. A create-shaped recipe that can
        // throw between the create and the delete is a recipe that edits the project on failure.
        var createdMarkerNeedsRemoval = true
        // Set once the restore's delete is sent and cleared only when a fresh read shows the probe
        // gone, so the cleanup never sends a second delete on top of an unconfirmed one.
        var restoreDeletePending = false
        defer {
            if createdMarkerNeedsRemoval {
                // THE CLEANUP VERIFIES. A first version issued one best-effort delete and moved on,
                // and a live run still left `qualification_phase_b_probe` in the project —
                // the marker list settles slowly enough that a single unchecked delete is not a
                // removal, it is a request. An unverified cleanup is the same shape as the
                // unverified success claims this whole change exists to remove, so it retries until
                // the probe is gone or its budget runs out — on fresh reads only.
                removeStagedMarkers(
                    session, startingAt: nextID + 900, names: [probeName],
                    deletePending: restoreDeletePending, tool: spec.tool.rawValue, cleanup: cleanup)
            }
        }

        let after = try observedMarkerCount(
            session, id: nextID, settling: .names(present: [probeName], absent: []),
            phase: "phase_b.readback")
        nextID += after.spent
        guard after.count == pre.count + 1 else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: marker count is \(after.count), expected \(pre.count + 1)")
        }
        // Delete the one just added, found BY NAME. See `markerIndex(named:in:)`.
        guard let createdIndex = markerIndex(named: probeName, in: after.raw) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: the marker count rose but no row carries \(probeName) — the "
                    + "cycle cannot identify what it created and will not delete by guess")
        }
        restoreDeletePending = true
        let restore = try invoke(
            session, id: nextID, tool: spec.tool.rawValue, command: "delete_marker",
            params: ["index": createdIndex], phase: "phase_b.restore")
        nextID += 1
        guard restore.isError == false else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: delete_marker refused — the probe marker is still in the project")
        }
        let restored = try observedMarkerCount(
            session, id: nextID, settling: .names(present: [], absent: [probeName]),
            phase: "phase_b.restore_readback")
        nextID += restored.spent
        guard restored.count == pre.count, markerIndex(named: probeName, in: restored.raw) == nil else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: marker count is \(restored.count), expected "
                    + "\(pre.count), and \(probeName) must be absent — a balanced count is not "
                    + "proof the right marker went")
        }
        // The restore is confirmed, so the cleanup above has nothing left to do. Clearing the flag
        // here rather than earlier keeps the window it covers exactly the window where a marker
        // exists and has not been proven gone.
        createdMarkerNeedsRemoval = false
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// #373 Phase B for the two marker operations that need a marker to already be there:
    /// `navigate.rename_marker` and `navigate.delete_marker`.
    ///
    /// Both are run against a marker this cycle STAGES, never against one the project came with.
    /// That is the difference between qualifying an operation and editing the user's arrangement to
    /// do it: a rename cycle that borrowed an existing marker would be correct on paper — it puts
    /// the name back — and would still have written to something it did not own, with a window
    /// where a crash leaves that marker called `qualification_phase_b_probe`.
    ///
    /// The staged marker means the record's `preState` is the list AFTER staging, which is the
    /// honest pre-state OF THE MUTATION rather than of the run. The staging create and the final
    /// removal both sit outside the record, and the removal is verified on every exit for the
    /// reason `markerCreateRestoreCycle` records: an unverified cleanup is a request.
    private func markerStagedRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        mode: MarkerStagedMode,
        cleanup: PhaseCCleanupWitness
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        let probeName = "qualification_phase_b_probe"
        let renamedName = "qualification_phase_b_renamed"

        let original = try observedMarkerCount(
            session, id: nextID, settling: .read, phase: "phase_b.stage_precondition")
        nextID += original.spent
        for leftover in [probeName, renamedName] where markerIndex(named: leftover, in: original.raw) != nil {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage_precondition: a marker named \(leftover) is already in the project "
                    + "— an earlier run left it, and this cycle cannot tell its own marker from "
                    + "that one")
        }
        let staged = try invoke(
            session, id: nextID, tool: spec.tool.rawValue, command: "create_marker",
            params: ["name": probeName], phase: "phase_b.stage")
        nextID += 1
        guard !Self.mutationSaysItFailed(staged.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.stage: create_marker refused, so there is nothing to exercise "
                    + "\(spec.id.rawValue) against: " + staged.text)
        }
        // A MARKER NOW EXISTS under one of two names, and every exit from here has to remove it.
        // `let` for the same reason as the history cycle: the staged marker is still there when the
        // record closes, because that is what "restored" means for a rename or a delete.
        let stagedMarkerNeedsRemoval = true
        // The delete-mode mutation IS a delete of the staged marker: from when it is sent until a
        // fresh read shows the marker gone, the cleanup must not send another on top of it.
        var mutationDeletePending = false
        defer {
            if stagedMarkerNeedsRemoval {
                // The mutation under test may have renamed it, so the cleanup looks for BOTH
                // names. A cleanup that only knew the name it staged would leave the marker
                // behind exactly when the rename half-succeeded.
                removeStagedMarkers(
                    session, startingAt: nextID + 900, names: [probeName, renamedName],
                    deletePending: mutationDeletePending, tool: spec.tool.rawValue, cleanup: cleanup)
            }
        }

        let pre = try observedMarkerCount(
            session, id: nextID, settling: .names(present: [probeName], absent: []),
            phase: "phase_b.pre_state")
        nextID += pre.spent
        guard let stagedIndex = markerIndex(named: probeName, in: pre.raw) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.pre_state: the staged marker \(probeName) is not in the list, so the "
                    + "cycle has no target it can name")
        }

        let mutationParams: [String: Any] = switch mode {
        case .rename: ["index": stagedIndex, "name": renamedName]
        case .delete: ["index": stagedIndex]
        }
        if mode == .delete { mutationDeletePending = true }
        let mutation = try invoke(
            session, id: nextID, tool: spec.tool.rawValue, command: spec.command,
            params: mutationParams, phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        nextID += 1
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }

        // WAIT ON THE NAME, not the length. A rename leaves the count where it was, so a
        // count-settled read is satisfied by the list as it stood BEFORE the write and the cycle
        // then refuses a rename Logic actually performed — measured 2026-09-14, on this recipe's
        // first live run.
        let afterSettle: MarkerSettle = switch mode {
        case .rename: .names(present: [renamedName], absent: [probeName])
        case .delete: .names(present: [], absent: [probeName])
        }
        let after = try observedMarkerCount(
            session, id: nextID, settling: afterSettle, phase: "phase_b.readback")
        nextID += after.spent
        switch mode {
        case .rename:
            guard after.count == pre.count,
                  markerIndex(named: probeName, in: after.raw) == nil,
                  markerIndex(named: renamedName, in: after.raw) != nil else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: after rename_marker the list must carry \(renamedName) and "
                        + "not \(probeName), at an unchanged count of \(pre.count); it reports "
                        + "\(after.count)")
            }
        case .delete:
            guard after.count == pre.count - 1,
                  markerIndex(named: probeName, in: after.raw) == nil else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: after delete_marker \(probeName) must be absent at a count "
                        + "of \(pre.count - 1); the list reports \(after.count)")
            }
            mutationDeletePending = false // a fresh read shows it gone
        }

        // The restore's target is resolved AGAIN from the readback rather than reused from the
        // pre-state. A delete shifts every later row down, so an index captured before the mutation
        // names a different marker afterwards — the mistake that made an earlier version of the
        // create cycle delete other people's markers while the count balanced.
        let restoreCommand: String
        let resolvedRestoreParams: [String: Any]
        switch mode {
        case .rename:
            guard let renamedIndex = markerIndex(named: renamedName, in: after.raw) else {
                throw QualificationTransportError.protocolViolation(
                    "phase_b.readback: \(renamedName) is not in the list, so the restore has no "
                        + "target it can name")
            }
            restoreCommand = spec.command
            resolvedRestoreParams = ["index": renamedIndex, "name": probeName]
        case .delete:
            restoreCommand = "create_marker"
            resolvedRestoreParams = ["name": probeName]
        }
        let restore = try invoke(
            session, id: nextID, tool: spec.tool.rawValue, command: restoreCommand,
            params: resolvedRestoreParams, phase: "phase_b.restore")
        nextID += 1
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: \(restoreCommand) refused the restore: "
                    + restore.text)
        }
        let restored = try observedMarkerCount(
            session, id: nextID,
            settling: .names(present: [probeName], absent: [renamedName]),
            phase: "phase_b.restore_readback")
        nextID += restored.spent
        guard restored.count == pre.count,
              markerIndex(named: probeName, in: restored.raw) != nil,
              markerIndex(named: renamedName, in: restored.raw) == nil else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: the list must be back to \(pre.count) rows carrying "
                    + "\(probeName) and not \(renamedName); it reports \(restored.count)")
        }

        // The staged marker is still there — it is what "restored" means for these two — so the
        // cleanup above is still owed, and the flag stays set. The record closes here; removing the
        // staging is not part of what the operation is being qualified for.
        _ = stagedMarkerNeedsRemoval
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// #373 Phase C: the track operations that are each other's restore.
    ///
    /// **NOT ENABLED, and the reason is a defect in this cycle's own verification.** It compares
    /// TRACK COUNTS, and a count is not a stable quantity here: `logic://tracks` reports the rows
    /// the arrange rail is showing, so expanding a track stack changes what the number counts
    /// without changing the project. Measured 2026-09-15 on the operator's project — before a
    /// sweep, 19 rows, `complete: false`, `collapsed_track_stack`, first row `Absolute Zero`;
    /// after, 19 rows, `complete: true`, first row `오디오 1`. The count matched and the content
    /// did not: the stack had expanded and a track this cycle created was still there. The
    /// count-based leak check passed a run that had left a track behind.
    ///
    /// The cycle's own reference checks are right — it deletes the `track_ref` that was not there
    /// before, and verifies that reference is gone. What is wrong is the SURROUNDING claim that a
    /// matching count means nothing was left. Fixing that means verifying against the reference SET
    /// rather than its size, and refusing outright when `complete` changes between the two reads,
    /// because then the two readings are not of the same thing.
    ///
    /// `create_audio` and `create_instrument` add a track; `delete` removes one. That makes a
    /// create-then-delete a COMPLETE cycle on the operator's own project — the same shape
    /// `markerCreateRestoreCycle` already proved — and it means these three do not have to wait for
    /// a disposable-project phase to carry evidence. The destructive operations that genuinely need
    /// one are the ones with no inverse.
    ///
    /// The created track is identified by its `track_ref`, never by an index. A delete addressed by
    /// position is the mistake that made an earlier marker cycle remove somebody else's marker
    /// while its count still balanced, and a track is a more expensive thing to lose.
    private func trackCreateRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        cleanup: PhaseCCleanupWitness
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id

        let pre = try observedTrackInventory(session, id: nextID, phase: "phase_c.pre_state")
        nextID += pre.spent
        let mutation = try invoke(
            session, id: nextID, tool: spec.tool.rawValue, command: spec.command, params: [:],
            phase: "phase_c.mutation", timeout: spec.deadline.seconds + 5)
        nextID += 1
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        // A TRACK NOW EXISTS and every exit has to remove it. A create cycle that can throw between
        // the create and the delete is a cycle that edits the project on failure — the lesson the
        // marker cycle paid for, and a track costs more than a marker.
        var createdNeedsRemoval = true
        // THE HANDLE THE CYCLE OWNS. Set once, at the instant the new track is unambiguous, and
        // read by the cleanup below. Asking again later is what failed: by the time the cleanup
        // runs, the only question it could ask was "what did the create say it made", and a create
        // whose modal reconciliation came back incomplete says nothing at all.
        var createdHandle: String?
        defer {
            if createdNeedsRemoval {
                var cleanupID = nextID + 900
                cleanup.note("entered")
                for attempt in 0..<3 {
                    cleanup.note("attempt \(attempt)")
                    // WAIT for the extra track before concluding there is none. The first version
                    // read ONCE with no settle and `break`ed when it saw nothing extra — so a
                    // create that landed AFTER the readback budget was never cleaned up. Measured
                    // 2026-09-15: two sweeps later the operator's project carried a leaked
                    // `오디오 2` and a pre-state of 22 tracks where the live project has 19. This
                    // is the same class the marker cycle paid for, and it bit again because a
                    // track create is slower than a marker create.
                    guard let seen = try? observedTrackInventory(
                        session, id: cleanupID, awaitingCount: pre.count + 1,
                        phase: "phase_c.cleanup_readback") else {
                        cleanup.note("inventory read FAILED")
                        break
                    }
                    cleanupID += seen.spent
                    cleanup.note("saw \(seen.count) rows complete=\(String(describing: seen.complete))")
                    // The SAME narrow rule the readback uses: the created name AND a reference
                    // that is new, with exactly one match. A cleanup allowed to delete "anything
                    // new" is the hazard, not the safety net — under a stack expansion every newly
                    // visible child looks new.
                    // THREE WAYS TO NAME IT, in order of how much the cycle controls them, and a
                    // refusal when none answers. The carried handle is the cycle's own and needs no
                    // one else's readback; the create's reported name is what the first version
                    // relied on ALONE, and a run that landed carried none of it; the selection is
                    // re-derived here for the case where the handle was never set because the
                    // readback itself threw.
                    let byHandle = createdHandle.flatMap { seen.refs.contains($0) ? $0 : nil }
                    let byName = Self.soleCreatedTrack(
                        named: Self.createdTrackName(from: mutation.text),
                        in: seen.rows, excluding: pre.refs)
                    let bySelection = Self.soleNewlySelectedTrack(
                        in: seen.rows, excluding: pre.refs)
                    guard let extra = byHandle ?? byName ?? bySelection else {
                        cleanup.note("no handle: carried="
                            + (createdHandle ?? "<none>")
                            + " name=" + (Self.createdTrackName(from: mutation.text) ?? "<none reported>")
                            + " selection=<none sole> — nothing deleted")
                        break
                    }
                    cleanup.note("deleting \(extra) via "
                        + (byHandle != nil ? "carried handle"
                            : byName != nil ? "reported name" : "selection"))
                    _ = try? invoke(
                        session, id: cleanupID, tool: "logic_tracks", command: "delete",
                        params: ["target_ref": extra], phase: "phase_c.cleanup")
                    cleanupID += 1
                    // AND VERIFY IT WENT. An unverified delete is a request, not a removal — the
                    // sentence the marker cycle already carries, applied to a costlier object.
                    guard let after = try? observedTrackInventory(
                        session, id: cleanupID, awaitingCount: pre.count,
                        phase: "phase_c.cleanup_verify") else {
                        cleanup.note("verify read FAILED — removal unconfirmed")
                        break
                    }
                    cleanupID += after.spent
                    if !after.refs.contains(extra) {
                        cleanup.note("confirmed gone")
                        break
                    }
                    cleanup.note("still present after delete")
                }
            }
        }

        let after = try observedTrackInventory(
            session, id: nextID, awaitingCount: pre.count + 1, phase: "phase_c.readback")
        nextID += after.spent
        // A COUNT IS NOT A STABLE QUANTITY HERE. `logic://tracks` reports the rows the arrange rail
        // is SHOWING, so expanding a track stack changes what the number counts without changing
        // the project. Measured 2026-09-15: a run this check called clean had swapped the
        // operator's first track for one of its own — 19 rows before and 19 after, `complete`
        // false then true. Two readings taken at different completeness are not readings of the
        // same thing, and the cycle refuses rather than comparing them.
        guard after.complete == pre.complete else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.readback: the track rail's completeness changed between readings "
                    + "(\(String(describing: pre.complete)) -> \(String(describing: after.complete))), "
                    + "so the before and after are not readings of the same thing")
        }
        guard Set(after.refs).isSuperset(of: pre.refs), after.count == pre.count + 1 else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.readback: the pre-state references must all still be present and exactly "
                    + "one must be added; count is \(after.count), expected \(pre.count + 1); "
                    + "the operation answered: " + mutation.text)
        }
        // The created track must match BOTH what the operation says it made and a reference that
        // was not in the pre-state, and there must be exactly one such track. "Any new reference"
        // is not safe: under a stack expansion every newly visible child is new.
        // The created track must be identified by something OBSERVED, and the first version of this
        // accepted exactly one source: the name the create reported. Measured 2026-09-15, a create
        // that landed reported no name at all, so the cycle had nothing to remove and left the
        // track in the operator's project. Logic SELECTS a newly created track and it is the only
        // selected one, so the selection answers where the report does not — and neither source is
        // allowed to point at a reference that was already there.
        let createdName = Self.createdTrackName(from: mutation.text)
        let named = Self.soleCreatedTrack(named: createdName, in: after.rows, excluding: pre.refs)
        let selected = Self.soleNewlySelectedTrack(in: after.rows, excluding: pre.refs)
        guard let createdRef = named ?? selected else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.readback: \(spec.id.rawValue) left exactly one new track but the cycle "
                    + "cannot say which: the reported name is "
                    + (createdName.map { "'\($0)'" } ?? "absent")
                    + " and no single new row is selected — it will not delete by guess")
        }
        // Two sources that answer with DIFFERENT tracks is not a tie to break. One of them is wrong
        // and the cycle does not know which, so it removes nothing.
        if let named, let selected, named != selected {
            throw QualificationTransportError.protocolViolation(
                "phase_c.readback: the reported name points at \(named) and the selection at "
                    + "\(selected); the cycle deletes only what both agree on or what only one "
                    + "of them can see")
        }
        createdHandle = createdRef
        let restore = try invoke(
            session, id: nextID, tool: "logic_tracks", command: "delete",
            params: ["target_ref": createdRef], phase: "phase_c.restore",
            timeout: spec.deadline.seconds + 5)
        nextID += 1
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.restore: delete refused — the created track is still in the project: "
                    + restore.text)
        }
        let restored = try observedTrackInventory(
            session, id: nextID, awaitingCount: pre.count, phase: "phase_c.restore_readback")
        nextID += restored.spent
        guard restored.complete == pre.complete else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.restore_readback: the track rail's completeness changed "
                    + "(\(String(describing: pre.complete)) -> \(String(describing: restored.complete))), "
                    + "so this reading cannot be compared with the pre-state")
        }
        // THE SET, not its size. A balanced count is not proof the right track went — and on a
        // project with a track stack it is not even proof the same rows are being counted.
        guard Set(restored.refs) == Set(pre.refs) else {
            let lost = Set(pre.refs).subtracting(restored.refs)
            let extra = Set(restored.refs).subtracting(pre.refs)
            throw QualificationTransportError.protocolViolation(
                "phase_c.restore_readback: the project did not come back — "
                    + "\(lost.count) reference(s) missing, \(extra.count) left behind")
        }
        createdNeedsRemoval = false
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// #373 Phase C for `tracks.delete`, against a track the cycle STAGES.
    ///
    /// Deleting one of the operator's tracks to prove a delete works would be the worst trade in
    /// this file. So the cycle creates its own, deletes that, and puts a track of the same kind
    /// back — and the restore is honest about what it restores: the COUNT and the KIND, not the
    /// identity. A created track has no prior identity to return to, and saying otherwise in a
    /// record that exists to be trusted would be worse than the gap it papers over.
    private func trackStagedDeleteCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        let original = try observedTrackInventory(session, id: nextID, phase: "phase_c.stage_precondition")
        nextID += original.spent

        let staged = try invoke(
            session, id: nextID, tool: "logic_tracks", command: "create_audio", params: [:],
            phase: "phase_c.stage", timeout: spec.deadline.seconds + 5)
        nextID += 1
        guard !Self.mutationSaysItFailed(staged.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.stage: create_audio refused, so there is nothing for \(spec.id.rawValue) "
                    + "to delete: " + staged.text)
        }
        // A TRACK NOW EXISTS. Every exit removes it, waiting for it to appear first and verifying
        // that it went — the shape the create cycle had to learn after it leaked one.
        var stagedNeedsRemoval = true
        // The handle the cycle owns, set the moment the staged track is unambiguous. It is
        // reassigned after the restore, because by then the track this cleanup must remove is the
        // REPLACEMENT and not the one that was staged.
        var stagedHandle: String?
        defer {
            if stagedNeedsRemoval {
                var cleanupID = nextID + 900
                for _ in 0..<3 {
                    guard let seen = try? observedTrackInventory(
                        session, id: cleanupID, awaitingCount: original.count + 1,
                        phase: "phase_c.cleanup_readback") else { break }
                    cleanupID += seen.spent
                    let byHandle = stagedHandle.flatMap { seen.refs.contains($0) ? $0 : nil }
                    guard let extra = byHandle
                        ?? Self.soleCreatedTrack(
                            named: Self.createdTrackName(from: staged.text),
                            in: seen.rows, excluding: original.refs)
                        ?? Self.soleNewlySelectedTrack(in: seen.rows, excluding: original.refs)
                    else { break }
                    _ = try? invoke(
                        session, id: cleanupID, tool: "logic_tracks", command: "delete",
                        params: ["target_ref": extra], phase: "phase_c.cleanup")
                    cleanupID += 1
                    guard let after = try? observedTrackInventory(
                        session, id: cleanupID, awaitingCount: original.count,
                        phase: "phase_c.cleanup_verify") else { break }
                    cleanupID += after.spent
                    if !after.refs.contains(extra) { break }
                }
            }
        }

        let pre = try observedTrackInventory(
            session, id: nextID, awaitingCount: original.count + 1, phase: "phase_c.pre_state")
        nextID += pre.spent
        let stagedName = Self.createdTrackName(from: staged.text)
        let stagedByName = Self.soleCreatedTrack(
            named: stagedName, in: pre.rows, excluding: original.refs)
        let stagedBySelection = Self.soleNewlySelectedTrack(
            in: pre.rows, excluding: original.refs)
        guard let stagedRef = stagedByName ?? stagedBySelection else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.pre_state: create_audio left exactly one new track but the cycle cannot "
                    + "say which: the reported name is "
                    + (stagedName.map { "'\($0)'" } ?? "absent")
                    + " and no single new row is selected — it will not delete by guess")
        }
        if let stagedByName, let stagedBySelection, stagedByName != stagedBySelection {
            throw QualificationTransportError.protocolViolation(
                "phase_c.pre_state: the reported name points at \(stagedByName) and the selection "
                    + "at \(stagedBySelection); the cycle deletes only what both agree on or what "
                    + "only one of them can see")
        }
        stagedHandle = stagedRef
        let mutation = try invoke(
            session, id: nextID, tool: spec.tool.rawValue, command: spec.command,
            params: ["target_ref": stagedRef], phase: "phase_c.mutation",
            timeout: spec.deadline.seconds + 5)
        nextID += 1
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        let after = try observedTrackInventory(
            session, id: nextID, awaitingCount: original.count, phase: "phase_c.readback")
        nextID += after.spent
        guard after.complete == original.complete else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.readback: the track rail's completeness changed between readings, so the "
                    + "before and after are not readings of the same thing")
        }
        guard Set(after.refs) == Set(original.refs), !after.refs.contains(stagedRef) else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.readback: the staged track must be gone at a count of \(original.count); "
                    + "the list reports \(after.count) and the reference is "
                    + (after.refs.contains(stagedRef) ? "still there" : "absent"))
        }
        stagedNeedsRemoval = false
        let restore = try invoke(
            session, id: nextID, tool: "logic_tracks", command: "create_audio", params: [:],
            phase: "phase_c.restore", timeout: spec.deadline.seconds + 5)
        nextID += 1
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.restore: create_audio refused the restore: " + restore.text)
        }
        stagedNeedsRemoval = true
        // THE STAGED REFERENCE IS DEAD HERE — the readback above proved it is gone. Leaving it in
        // the handle would point the cleanup at a track that no longer exists and, worse, make it
        // look like the cleanup had an answer. Clear it before the restore's own track appears.
        stagedHandle = nil
        let restored = try observedTrackInventory(
            session, id: nextID, awaitingCount: original.count + 1,
            phase: "phase_c.restore_readback")
        nextID += restored.spent
        guard restored.complete == original.complete else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.restore_readback: the track rail's completeness changed, so this reading "
                    + "cannot be compared with the pre-state")
        }
        // Every reference that was there before must still be there, plus exactly one new one —
        // the replacement. The restore returns the COUNT and the KIND, never the identity.
        guard Set(restored.refs).isSuperset(of: original.refs),
              restored.count == original.count + 1 else {
            throw QualificationTransportError.protocolViolation(
                "phase_c.restore_readback: the pre-state references must all still be present with "
                    + "exactly one replacement added; count is \(restored.count), expected "
                    + "\(original.count + 1)")
        }
        // The replacement is what the cleanup must now remove. Same two sources, same refusal when
        // they disagree — and when neither answers the cleanup re-derives, which is why clearing
        // the dead handle above matters more than setting this one.
        let replacementByName = Self.soleCreatedTrack(
            named: Self.createdTrackName(from: restore.text),
            in: restored.rows, excluding: original.refs)
        let replacementBySelection = Self.soleNewlySelectedTrack(
            in: restored.rows, excluding: original.refs)
        if replacementByName == nil || replacementBySelection == nil
            || replacementByName == replacementBySelection {
            stagedHandle = replacementByName ?? replacementBySelection
        }
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// The reference of the sole SELECTED row whose reference is new, or nil when that is not
    /// exactly one row.
    ///
    /// The cycle cannot rely on the create to name what it created: measured 2026-09-15, a create
    /// that LANDED reported no `observed_track_name` because its own modal reconciliation came back
    /// incomplete, and the cleanup then had nothing it could safely delete. Logic selects a newly
    /// created track and it is the only selected one — measured the same day, twice — so the cycle
    /// takes THAT as its handle, once and immediately, and carries the reference rather than asking
    /// again later.
    ///
    /// The handle is a reference, never a row position. Renaming the track to a name the cycle owns
    /// would be a second identity, but `tracks.rename` is driven by a bare `index`
    /// (`AccessibilityChannel+Tracks.swift:1714`), so taking that route would put positional
    /// targeting back inside the harness to remove a dependency on a readback. The reference is
    /// already an identity the cycle controls; a second one is not worth that.
    static func soleNewlySelectedTrack(
        in rows: [[String: Any]],
        excluding preStateRefs: [String]
    ) -> String? {
        let known = Set(preStateRefs)
        let matches = rows.compactMap { row -> String? in
            guard (row["isSelected"] as? Bool) == true,
                  let ref = row["track_ref"] as? String,
                  !known.contains(ref) else { return nil }
            return ref
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// What a Phase C cleanup actually did, written as it happens so a refusal can carry it.
    ///
    /// The cleanup runs in a `defer`, after the error that triggered it was already built, so its
    /// story cannot go into that message directly. Without a witness the only thing a leak leaves
    /// behind is the leak — which is how four of them in a row got diagnosed by guesswork.
    /// A display-mode hold ends the drive. The marker and playhead catches turn ordinary refusals
    /// into a report, so they call this first: the abort then carries the cleanup they completed
    /// (a withheld marker delete, deferred playhead-restore diagnostics) instead of the next probe
    /// throwing the hold without it.
    static func abortIfDisplayModeHeld(
        _ session: QualificationSubprocessSession, cleanup: PhaseCCleanupWitness
    ) throws {
        guard let held = session.displayModeHoldReason else { return }
        throw QualificationTransportError.recoveryUnconfirmed(
            "\(held); cleanup: \(cleanup.summary)")
    }

    final class PhaseCCleanupWitness: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [String] = []

        func note(_ step: String) {
            lock.lock(); defer { lock.unlock() }
            steps.append(step)
        }

        var summary: String {
            lock.lock(); defer { lock.unlock() }
            return steps.isEmpty ? "cleanup did not run" : steps.joined(separator: " -> ")
        }
    }

    /// The single track a Phase C cycle is allowed to delete, or nil when that is not exactly one.
    ///
    /// Both conditions, never one: the row carries the name the create REPORTED, and its reference
    /// was not in the pre-state. "A reference that is new" alone is unsafe — if the track stack
    /// expands mid-run every newly visible child is new, and the rule would then be free to name
    /// one of the operator's tracks.
    ///
    /// nil means REFUSE. Zero matches and several matches are both answers the caller must not
    /// paper over with a guess, and they are deliberately not distinguished here: neither one
    /// licenses a delete.
    static func soleCreatedTrack(
        named createdName: String?,
        in rows: [[String: Any]],
        excluding preStateRefs: [String]
    ) -> String? {
        guard let createdName,
              !createdName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let known = Set(preStateRefs)
        let matches = rows.compactMap { row -> String? in
            guard (row["name"] as? String) == createdName,
                  let ref = row["track_ref"] as? String,
                  !known.contains(ref) else { return nil }
            return ref
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The name the create operation says it made, or nil when it could not read one.
    ///
    /// The cycles identify what they created by this name AND by a reference that was not in the
    /// pre-state — both, and exactly one candidate — instead of by "any reference that is new".
    /// Measured 2026-09-15: if the track stack EXPANDS mid-run, every newly visible child is a
    /// reference that was not in the pre-state, so the looser rule can name one of the OPERATOR'S
    /// tracks. Narrowing it is what makes that unreachable; refusing when the name is absent is
    /// what keeps a guess from filling the gap.
    private static func createdTrackName(from envelope: String) -> String? {
        guard let data = envelope.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = object["observed_track_name"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return name
    }

    /// The track references currently in the project, with the raw body they were read from.
    ///
    /// `awaitingCount` is what the caller is waiting FOR; nil means "just read". Same discipline as
    /// the marker settle: waiting is not relaxing the assertion, the loop exits early only on the
    /// count the caller already decided is correct.
    private func observedTrackInventory(
        _ session: QualificationSubprocessSession,
        id: Int,
        awaitingCount: Int? = nil,
        phase: String
    ) throws -> (count: Int, refs: [String], rows: [[String: Any]], complete: Bool?, raw: String, spent: Int) {
        var spent = 0
        var last: (Int, [String], [[String: Any]], Bool?, String)?
        for attempt in 0..<6 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.8) }
            _ = try? invoke(
                session, id: id + spent, tool: "logic_system", command: "refresh_cache",
                params: [:], phase: "\(phase).refresh")
            spent += 1
            let data = try resourceReadback(
                session, id: id + spent, uri: "logic://tracks", phase: phase)
            spent += 1
            let raw = String(decoding: data, as: UTF8.self)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["data"] as? [[String: Any]] else {
                throw QualificationTransportError.protocolViolation(
                    "\(phase): logic://tracks did not report any rows")
            }
            let refs = rows.compactMap { $0["track_ref"] as? String }
            last = (rows.count, refs, rows, object["complete"] as? Bool, raw)
            if awaitingCount == nil || rows.count == awaitingCount { break }
        }
        guard let last else {
            throw QualificationTransportError.protocolViolation(
                "\(phase): logic://tracks was never read")
        }
        return (last.0, last.1, last.2, last.3, last.4, spent)
    }

    /// #373 Phase C: the track creations whose restore is a delete of what they made.
    ///
    /// **EMPTY ON PURPOSE — the cycle is written, measured and NOT enabled.** It completes when
    /// driven on its own (create State A, delete State A, count back where it started), and a
    /// sweep driven from the CLI left the project at the count it found. A sweep driven from the
    /// live-gate test then left a track behind anyway, a second time, and the difference between
    /// those two runs is not understood.
    ///
    /// A recipe that can add a track to the operator's project and not remove it does not belong
    /// in a run that touches the operator's project, whatever its evidence would be worth. It
    /// re-enters this set when a run that leaks is understood and a run that does not is
    /// reproducible — not before, and not on the strength of one clean measurement.
    ///
    /// Membership here is what a sweep executes; the cycle below stays so the next attempt starts
    /// from measured code rather than from a description of it.
    /// ONE switch for every Phase C track cycle, because two switches is how the last leak got
    /// out: the create cycle was disabled and the staged-DELETE cycle — which stages by creating a
    /// track — was not, so it kept running and kept leaking. A kill switch that does not cover
    /// every path that writes is not a kill switch.
    ///
    /// **false** until a leaking run is explained AND a clean one is reproducible. The reference-set
    /// verification and the completeness refusal below are necessary and are not, on their own,
    /// that proof.
    static let phaseCTrackCyclesEnabled = false

    static let trackCreateRestoreOperations: Set<OperationID> = [
        .tracksCreateAudio,
        .tracksCreateInstrument,
    ]

    static func mutationRestorePolicy(
        for operation: OperationID
    ) -> QualificationMutationRestorePolicy? {
        if trackCreateRestoreOperations.contains(operation) { return .trackCreate }
        if operation == .tracksDelete { return .trackDelete }
        if let field = valueRestoreReadbackField[operation] { return .trackNumeric(field: field) }
        if let field = booleanToggleReadbackField[operation] { return .trackBoolean(field: field) }
        if operation == .tracksRename || historyRestoreDirection[operation] != nil { return .trackName }
        if operation == .tracksSelect { return .trackSelection }
        if transportExpectedPlaying[operation] != nil {
            if operation == .transportPause { return .transportMotion(expected: .paused) }
            return .transportMotion(expected: operation == .transportPlay ? .moving : .stopped)
        }
        if let field = parameterlessToggleField[operation] { return .transportToggle(field: field) }
        if operation == .transportSetTempo || operation == .projectOfflineEdit { return .tempo }
        if let direction = playheadStepDirections[operation] { return .playheadStep(direction: direction) }
        if operation == .systemExportSupportBundle { return .ownedFileArtifact }
        if playheadRestoreOperations.contains(operation) || operation == .navigateGotoMarker {
            return .playheadPosition
        }
        if operation == .navigateCreateMarker || markerStagedRestoreMode[operation] != nil {
            return .markerNames
        }
        return nil
    }

    /// Which staged-marker shape a `markerStagedRestoreCycle` run is exercising.
    enum MarkerStagedMode: Sendable {
        /// `navigate.rename_marker`: write a new name, read it back, write the old one.
        case rename
        /// `navigate.delete_marker`: remove the staged marker, read its absence, re-create it.
        case delete
    }

    /// ADR-001-c / #373 Phase B: the write-and-readback cycle, on one operation.
    ///
    /// The issue's own status line said Phase B "needs a write-and-read-back qualification mode,
    /// which does not exist" — and the record type for it DID exist, with exactly these five
    /// fields, while nothing in the tree constructed one. This is that constructor.
    ///
    /// `tracks.set_mute` is the first operation to get a recipe because it is the safest shape the
    /// registry has: `Mutability.mutating`, reversible by definition, and with an independent
    /// readback (`logic://tracks`) that is not the write's own answer. The cycle is
    /// pre-state → mutation → readback → restore → restore-readback, and EVERY step is checked:
    ///
    ///   * the mutation must actually flip the observed state, or an operation that did nothing
    ///     would pass by agreeing with a stale reading;
    ///   * the restore must return it to the pre-state EXACTLY, read back rather than assumed.
    ///
    /// A record is returned ONLY when all of that held. There is no failure case in the record
    /// type, and that absence is the guard: a cycle that did not verify produces no evidence, so
    /// `status` cannot see one.
    private func booleanToggleRestoreCycle(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        spec: OperationSpec,
        readbackField: String
    ) throws -> (record: QualificationMutationRestoreRecord, nextID: Int) {
        var nextID = id
        // Each observation spends TWO ids — a refresh and the resource read — so the step counter
        // advances by two for reads and one for writes.
        func readStep() -> Int { defer { nextID += 2 }; return nextID }
        func step() -> Int { defer { nextID += 1 }; return nextID }

        // THE TARGET IS THE SELECTED TRACK, read back from Logic. A write on Logic 13 acts only on
        // the selected row, so addressing a fixed index asked the product for a track it cannot
        // act on (`tracks.arm` refused: "track 0 is not the selected row"). The selection is not
        // changed here: the starting state has exactly one selected track and the cycle leaves it
        // selected.
        let target = try selectedTrackTarget(
            session, id: nextID, phase: "phase_b.target_selection")
        nextID += target.spent
        let trackIndex = target.index

        // A POLLED read spends more than two ids, so each one advances `nextID` by what it
        // actually spent. Keeping `readStep()`'s fixed two here would hand a later step an id this
        // read had already used, and the transport matches responses by id.
        let pre = try observedTrackFlag(
            session, id: nextID, trackIndex: trackIndex, field: readbackField,
            phase: "phase_b.pre_state")
        nextID += pre.spent
        let mutation = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["index": trackIndex, "enabled": !pre.value], phase: "phase_b.mutation",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(mutation.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.mutation: \(spec.id.rawValue) refused the real request: "
                    + mutation.text)
        }
        let after = try observedTrackFlag(
            session, id: nextID, trackIndex: trackIndex, field: readbackField,
            phase: "phase_b.readback", awaiting: !pre.value)
        nextID += after.spent
        guard after.value == !pre.value else {
            // CARRY THE OPERATION'S OWN ANSWER. Without it this refusal says only that a field did
            // not move and discards the one thing that says WHY — measured 2026-09-14, when
            // `tracks.arm` failed here inside the sweep while the identical call moved the flag in
            // a standalone drive, and the envelope that would have separated the two was gone.
            throw QualificationTransportError.protocolViolation(
                "phase_b.readback: \(readbackField) did not move — observed \(after.value), "
                    + "expected \(!pre.value); the operation answered: "
                    + mutation.text)
        }
        let restore = try invoke(
            session, id: step(), tool: spec.tool.rawValue, command: spec.command,
            params: ["index": trackIndex, "enabled": pre.value], phase: "phase_b.restore",
            timeout: spec.deadline.seconds + 5)
        guard !Self.mutationSaysItFailed(restore.text) else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore: \(spec.id.rawValue) refused the restore: "
                    + restore.text)
        }
        let restored = try observedTrackFlag(
            session, id: nextID, trackIndex: trackIndex, field: readbackField,
            phase: "phase_b.restore_readback", awaiting: pre.value)
        nextID += restored.spent
        guard restored.value == pre.value else {
            throw QualificationTransportError.protocolViolation(
                "phase_b.restore_readback: \(readbackField) not restored — observed "
                    + "\(restored.value), expected \(pre.value); the restore answered: "
                    + restore.text)
        }
        return (
            QualificationMutationRestoreRecord(
                operationID: spec.id.rawValue,
                preState: pre.raw,
                mutation: mutation.text,
                readback: after.raw,
                restore: restore.text,
                restoreReadback: restored.raw
            ),
            nextID
        )
    }

    /// Inputs shared by the non-mutating operation probes.
    ///
    /// `system.clear_traces` receives `confirmed:true`: its destructive scope is the in-process
    /// trace store, the runner reads the trace evidence it needs before entering the operation
    /// loop, and the operation itself writes the durable receipt its oracle verifies. Sending
    /// `false` only exercised the confirmation refusal and permanently misclassified correct
    /// validation as a live-gate failure.
    /// One spelling of the key, shared by the seed and the probe. Two literals would be two
    /// places to keep in step, and the failure mode is silent: `saga_status` would look up a
    /// record nothing wrote and report exactly what it reported before the seed existed.
    static let sagaProbeIdempotencyKey = "qualification-read-probe"
    static let qualificationAudioProbePath = "/System/Library/Sounds/Ping.aiff"
    static let mixerReadProbeOperationIDs: Set<OperationID> = [
        .mixerGetOutputVerified,
        .mixerGetInputBusVerified,
        .mixerGetSendDestinationVerified,
        .mixerGetSendBypassVerified,
    ]
    static let consentFirstMutationProbeOperationIDs: Set<OperationID> = [
        .systemSetupArmKey,
        .systemSetupControlSurface,
        .systemSetupMIDIKeyCommands,
    ]
    enum SessionInspectionSeedPurpose: Sendable {
        case planner
        case mixerRead
        /// #1688: organize_plan types tracks only through owned strip associations, which need
        /// navigation. Like any navigating seed it is one-shot.
        case organizer

        var maximumAttempts: Int {
            switch self {
            case .planner: 2
            case .mixerRead, .organizer: 1
            }
        }
    }
    static let mixerInspectionSeedDomains = ["strips"]

    /// The inspection a retained-snapshot planner is seeded with, or nil when it needs none.
    static func sessionInspectionSeedPurpose(for operation: OperationID) -> SessionInspectionSeedPurpose? {
        switch operation {
        case .projectPlanSessionRepair: .planner
        case .projectOrganizePlan: .organizer
        default: nil
        }
    }

    static func sessionInspectionSeedRequestParams(
        for purpose: SessionInspectionSeedPurpose
    ) -> [String: Any] {
        switch purpose {
        case .planner:
            return [:]
        case .mixerRead:
            return [
                "scope": "whole_project",
                "domains": mixerInspectionSeedDomains,
                "allow_ui_navigation": false,
            ]
        case .organizer:
            return [
                "scope": "whole_project",
                "domains": ["tracks", "strips", "associations"],
                "allow_ui_navigation": true,
            ]
        }
    }
    static let pluginReadProbeOperationIDs: Set<OperationID> = [
        .pluginsGetHostParameterManifest,
        .pluginsGetParamVerified,
        .pluginsGetChannelEQStateVerified,
        .pluginsPlanParameterChanges,
    ]
    static let qualificationHostBuildFingerprint = "logic-pro-mcp-qualification-unverified"

    /// Match the optional menu observations emitted by reportedSendSlots.
    /// They are historical evidence, never parameters for a new read.
    private static func validSendMenuEvidence(_ slot: [String: Any], state: SendSlotState) -> Bool {
        if slot["checked_nonrouting_titles"] != nil || slot["nonrouting_source"] != nil {
            guard state == .occupiedKnownDestination,
                  let titles = slot["checked_nonrouting_titles"] as? [String], !titles.isEmpty,
                  titles.allSatisfy(AccessibilityChannel.isNonRoutingSendTitle),
                  slot["nonrouting_source"] as? String == "ax_send_menu_checkmark" else { return false }
        }
        if slot["mode"] != nil || slot["independent_pan"] != nil || slot["mode_source"] != nil {
            guard state == .occupiedKnownDestination,
                  let rawMode = slot["mode"] as? String, let mode = AccessibilityChannel.SendMode(rawValue: rawMode),
                  let pan = slot["independent_pan"], JSONInspector.isBoolean(pan),
                  slot["mode_source"] as? String == "ax_send_mode_menu_census" else { return false }
            // When both reads survived, their checkmarks must describe one mode
            // and the same Independent Pan setting. Other checks are unrelated.
            if let titles = slot["checked_nonrouting_titles"] as? [String] {
                typealias Mode = AccessibilityChannel.SendMode
                guard titles.compactMap(Mode.fromMenuTitle) == [mode],
                      titles.filter(Mode.isIndependentPanTitle).count == (pan as? Bool == true ? 1 : 0)
                else { return false }
            }
        }
        return true
    }

    /// A request-owned read can age out while references are issued. Only
    /// presentation and population-end limitations leave individual rows usable.
    private static func validMixerCoverage(_ section: [String: Any], witnesses: [String: Any]) -> Bool {
        typealias Reason = SessionPopulationObservation.Reason
        guard section["coverage"] as? String == "partial",
              let reasons = section["reasons"] as? [String] else { return false }
        let unread = [Reason.mixerFiltersUnread.rawValue]
        guard let raw = witnesses["presentation"] else { return reasons == unread }
        // The passive reader emits all filter keys, using null for an unread control.
        guard let view = raw as? [String: Any], let mode = view["mode"],
              mode is NSNull || ["all", "tracks", "single"].contains(mode as? String ?? ""),
              let filters = view["type_filters"] as? [String: Any],
              Set(filters.keys) == Set(SessionPopulationObservation.MixerPresentation().typeFilters.keys),
              filters.values.allSatisfy({ $0 is NSNull || JSONInspector.isBoolean($0) }) else { return false }
        guard let selected = mode as? String, let enabled = filters as? [String: Bool] else {
            return reasons == unread
        }
        let countOnly = Reason.countIsTheOnlyEndWitness.rawValue
        if selected == "all", enabled.values.allSatisfy({ $0 }) { return reasons == [countOnly] }
        return reasons.count == 2 && reasons.contains(Reason.mixerPresentationFiltered.rawValue)
            && reasons.contains(countOnly)
    }

    // A legacy display alone cannot supply an endpoint. When both forms are
    // present, they must describe the same AX read, even on non-target strips.
    private static func consistentSlotFields(
        _ strip: [String: Any], slot: String, label: String
    ) -> Bool {
        let observation = strip[slot + "_observation"] as? [String: Any]
        if let status = strip[slot + "_status"] {
            guard let value = status as? String,
                  value == (observation?["state"] as? String ?? "not_read") else { return false }
        }
        guard let observation, let display = strip[slot] else { return true }
        guard let text = display as? String, let observed = observation[label] as? String else { return false }
        return text.utf8.elementsEqual(observed.utf8)
    }

    /// Read-only Mixer probes must address the exact physical sources the current server issued.
    /// Names and Arrange indices cannot substitute for a `mix_` reference: Aux and output strips
    /// have no safe Arrange ordinal, and duplicate names are ordinary. The resource's typed slot
    /// observations decide which operation can be attempted; untyped display bytes never grant a
    /// send or input capability.
    /// `nil` means the inspection itself was not admissible. An empty dictionary is different:
    /// the inspection was current, request-owned and read-only, but this project did not expose a
    /// physical source suitable for the requested probe. The live gate must keep that distinction
    /// so unsafe evidence remains a failure while an honest fixture gap remains visible as an
    /// environmental precondition.
    static func validatedMixerReadProbeParams(
        from resourceData: Data
    ) -> [OperationID: [String: Any]]? {
        guard let envelope = try? JSONSerialization.jsonObject(with: resourceData) as? [String: Any]
        else { return nil }
        guard let snapshotID = envelope["snapshot_id"] as? String, !snapshotID.isEmpty,
              envelope["schema"] as? String == "logic_pro_mcp_session_population.v1",
              let readOnly = envelope["read_only"], JSONInspector.isBoolean(readOnly),
              readOnly as? Bool == true,
              envelope["scope"] as? String == "whole_project",
              envelope["requested_domains"] as? [String] == mixerInspectionSeedDomains,
              let sources = envelope["sources"] as? [String: Any],
              sources["strips"] as? String == "ax_request_read",
              let section = envelope["strips"] as? [String: Any],
              // Complete coverage requires a restored Select All census. This passive
              // request cannot supply that evidence. Even partial rows must all arrive.
              let strips = section["rows"] as? [[String: Any]],
              let witnesses = section["witnesses"] as? [String: Any],
              validMixerCoverage(section, witnesses: witnesses),
              let count = witnesses["count"], JSONInspector.integer(of: count) == strips.count,
              witnesses["expected_count"] == nil, witnesses["population_end_source"] == nil,
              let effects = envelope["ui_effects"] as? [String: Any],
              let navigationPerformed = effects["navigation_performed"],
              JSONInspector.isBoolean(navigationPerformed),
              navigationPerformed as? Bool == false,
              effects["restoration"] as? String == "not_applicable",
              effects["attempted"] as? [String] == [],
              effects["changed"] as? [String] == [],
              effects["reason"] == nil || effects["reason"] is NSNull else {
            return nil
        }
        var params: [OperationID: [String: Any]] = [:]
        var seen = Set<String>()
        var fallbackOutput: String?
        // The request reader enumerates every visible strip in order. Validate
        // that order even for rows after the first usable physical reference.
        for (index, strip) in strips.enumerated() {
            guard let rawIndex = strip["strip_index"], JSONInspector.integer(of: rawIndex) == index,
                  let reference = strip["mixer_strip_ref"] as? String,
                  reference.hasPrefix("mix_"), reference.count > 4, seen.insert(reference).inserted,
                  consistentSlotFields(strip, slot: "input", label: "source"),
                  consistentSlotFields(strip, slot: "output", label: "destination") else { return nil }

            if let rawOutput = strip["output_observation"] {
                guard let observation = rawOutput as? [String: Any],
                      let state = observation["state"] as? String else { return nil }
                switch state {
                case "observed_destination":
                    guard let destination = observation["destination"] as? String, !destination.isEmpty else { return nil }
                    if params[.mixerGetOutputVerified] == nil {
                        if OutputAssignment.observed(slotLabel: destination) != nil {
                            params[.mixerGetOutputVerified] = ["target_ref": reference]
                        } else if fallbackOutput == nil, !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            fallbackOutput = reference
                        }
                    }
                case "no_slot", "unreadable":
                    guard observation["destination"] == nil
                            || observation["destination"] is NSNull else { return nil }
                default:
                    return nil
                }
            }
            if let rawInput = strip["input_observation"] {
                guard let observation = rawInput as? [String: Any],
                      let state = observation["state"] as? String else { return nil }
                switch state {
                case "observed_source":
                    guard let source = observation["source"] as? String, !source.isEmpty else { return nil }
                    if params[.mixerGetInputBusVerified] == nil,
                       InputAssignment.classifiedMenuTitle(source)?.busOutputAssignment != nil {
                        params[.mixerGetInputBusVerified] = ["target_ref": reference]
                    }
                case "no_slot", "unreadable":
                    guard observation["source"] == nil
                            || observation["source"] is NSNull else { return nil }
                default:
                    return nil
                }
            }
            guard let rawSlots = strip["send_slots"] else { continue }
            guard let slots = rawSlots as? [[String: Any]] else { return nil }
            // The reader appends every slot, including empty and unreadable entries.
            // Partial strip coverage does not renumber or filter a strip's Send census.
            for (position, slot) in slots.enumerated() {
                guard let rawOrdinal = slot["ordinal"], let ordinal = JSONInspector.integer(of: rawOrdinal),
                      ordinal == position,
                      let rawState = slot["state"] as? String,
                      let state = SendSlotState(rawValue: rawState),
                      validSendMenuEvidence(slot, state: state) else { return nil }
                // Validate the report before classifying a fixture gap. Only a checked
                // occupied slot can carry an endpoint, and it never seeds the probe itself.
                if state == .occupiedKnownDestination {
                    guard slot["destination_source"] as? String == "ax_send_menu_checkmark",
                          let token = slot["checked_destination"] as? String,
                          let assignment = OutputAssignment(token: token),
                          assignment != .noOutput, assignment.token == token else { return nil }
                } else {
                    guard slot["checked_destination"] == nil, slot["destination_source"] == nil else { return nil }
                }
                switch state {
                case .observedEmpty, .unreadable:
                    guard slot["bypassed"] == nil, slot["destination_display"] == nil,
                          slot["level_raw"] == nil, slot["level_description"] == nil else { return nil }
                    continue
                case .occupiedUnknownDestination, .occupiedKnownDestination:
                    if let raw = slot["level_raw"], JSONInspector.number(of: raw)?.isFinite != true { return nil }
                    if let label = slot["level_description"], !(label is String) { return nil }
                    if let display = slot["destination_display"], !(display is String) { return nil }
                }
                let target: [String: Any] = ["target_ref": reference, "ordinal": ordinal]
                if params[.mixerGetSendDestinationVerified] == nil {
                    params[.mixerGetSendDestinationVerified] = target
                }
                guard let bypassed = slot["bypassed"] else { continue }
                guard JSONInspector.isBoolean(bypassed) else { return nil }
                if params[.mixerGetSendBypassVerified] == nil {
                    // The assigned group exposes a checkbox. Prefer it over a legacy
                    // occupancy-only slot, but leave menu verification to the reader.
                    params[.mixerGetSendDestinationVerified] = target
                    params[.mixerGetSendBypassVerified] = target
                }
            }
        }
        // An observed label can identify a readable slot without proving
        // its route. Only the physical reference goes to the independent read.
        if params[.mixerGetOutputVerified] == nil, let fallbackOutput {
            params[.mixerGetOutputVerified] = ["target_ref": fallbackOutput]
        }
        return params
    }

    static func mixerReadProbeParams(from resourceData: Data) -> [OperationID: [String: Any]] {
        validatedMixerReadProbeParams(from: resourceData) ?? [:]
    }

    /// Build live plug-in read probes only from complete inventory responses that issued current
    /// `ins_` references. The catalog narrows those physical insert observations to readers the
    /// shipped dispatcher can actually execute; an occupied name alone grants no parameter
    /// capability. Plan probes use the planner's stricter raw-unit predicate and never authorize
    /// application.
    static func validatedPluginReadProbeParams(
        from inventoryResponses: [Data]
    ) -> [OperationID: [String: Any]]? {
        struct Candidate {
            let reference: String
            let pluginID: String
            let entry: StockPluginCatalogEntry
            let order: Int
        }

        var candidates: [Candidate] = []
        for data in inventoryResponses {
            guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  envelope["state"] as? String == "A",
                  envelope["complete"] as? Bool == true,
                  let plugins = envelope["plugins"] as? [[String: Any]] else { return nil }
            for plugin in plugins {
                guard let readStatus = plugin["read_status"] as? String,
                      let occupied = plugin["occupied"] as? Bool else { return nil }
                switch readStatus {
                case "empty":
                    guard !occupied, plugin["plugin_id"] is NSNull else { return nil }
                    continue
                case "ok":
                    guard occupied else { return nil }
                case "unreadable", "unclassified":
                    // A producer cannot call an inventory complete while retaining an unreadable
                    // or unclassified row.
                    return nil
                default:
                    return nil
                }
                guard let reference = plugin["plugin_insert_ref"] as? String,
                      reference.hasPrefix("ins_"), reference.count > 4,
                      plugin.keys.contains("plugin_id") else { return nil }
                if plugin["plugin_id"] is NSNull {
                    // A readable third-party/non-catalog insert is a valid observation, but it
                    // cannot authorize one of the catalog-backed qualification probes.
                    continue
                }
                guard let pluginID = plugin["plugin_id"] as? String,
                      !pluginID.isEmpty else { return nil }
                guard let entry = VerifiedPluginCatalog.productionEntryLookup(pluginID) else {
                    // The producer represents a readable non-catalog insert with JSON null.
                    // A non-null unknown id is contradictory discovery, not an empty fixture.
                    return nil
                }
                candidates.append(Candidate(
                    reference: reference,
                    pluginID: pluginID,
                    entry: entry,
                    order: candidates.count
                ))
            }
        }

        var params: [OperationID: [String: Any]] = [:]
        if let candidate = candidates.first {
            params[.pluginsGetHostParameterManifest] = [
                "target_ref": candidate.reference,
                "expected_build_fingerprint": Self.qualificationHostBuildFingerprint,
            ]
        }

        // Gain's scalar is the least invasive measured reader in the qualification fixture. Keep
        // deterministic inventory order for every other catalog-backed plug-in.
        let scalarCandidates = candidates.sorted { lhs, rhs in
            let lhsPriority = lhs.pluginID == "logic.stock.effect.gain" ? 0 : 1
            let rhsPriority = rhs.pluginID == "logic.stock.effect.gain" ? 0 : 1
            return lhsPriority == rhsPriority ? lhs.order < rhs.order : lhsPriority < rhsPriority
        }
        if let selected = scalarCandidates.lazy.compactMap({ candidate -> (Candidate, StockPluginParameterMetadata)? in
            guard let parameter = candidate.entry.parameters.first(where: Self.pluginParameterIsReadable)
            else { return nil }
            return (candidate, parameter)
        }).first {
            params[.pluginsGetParamVerified] = [
                "target_ref": selected.0.reference,
                "param": selected.1.id,
            ]
        }

        if let channelEQ = candidates.first(where: {
            $0.pluginID == "logic.stock.effect.channel_eq"
        }) {
            params[.pluginsGetChannelEQStateVerified] = ["target_ref": channelEQ.reference]
        }

        if let selected = candidates.lazy.compactMap({ candidate
            -> (Candidate, StockPluginParameterMetadata, Any)? in
            guard let parameter = candidate.entry.parameters.first(where: Self.pluginParameterIsPlanReadable),
                  let value = Self.qualificationPlanValue(for: parameter) else { return nil }
            return (candidate, parameter, value)
        }).first, let unit = selected.1.unit {
            params[.pluginsPlanParameterChanges] = [
                "target_ref": selected.0.reference,
                "changes": [[
                    "param": selected.1.id,
                    "value": selected.2,
                    "unit": unit,
                ] as [String: Any]],
            ]
        }
        return params
    }

    static func pluginReadProbeParams(from inventoryResponses: [Data]) -> [OperationID: [String: Any]] {
        validatedPluginReadProbeParams(from: inventoryResponses) ?? [:]
    }

    /// Prepare plug-in probes from their own two authorities only. Session inspection is a Mixer
    /// source and must not suppress a valid plug-in inventory when that unrelated read refuses.
    static func isTypedBindingRefusal(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["state"] as? String == "B",
              let success = object["success"], JSONInspector.isBoolean(success), success as? Bool == true,
              let verified = object["verified"], JSONInspector.isBoolean(verified), verified as? Bool == false,
              object["reason"] as? String == "readback_unavailable",
              object["binding_refusal_reason"] as? String == "arrange_name_ambiguous",
              object["plugins"] == nil else { return false }
        return true
    }

    static func preparePluginReadProbeParams(
        tracksRead: () throws -> Data,
        inventoryRead: (Int) throws -> Data
    ) throws -> [OperationID: [String: Any]] {
        let tracksData = try tracksRead()
        guard let trackIndices = validatedPluginInventoryTrackIndices(from: tracksData) else {
            throw QualificationTransportError.protocolViolation(
                "plugin_read_probe_tracks: response was not a complete live referenced Arrange inventory"
            )
        }
        // A track the product itself refuses to name (two Arrange tracks carry its name) answers
        // with this exact typed binding refusal. It reports no inserts, so it can neither supply
        // nor contradict a probe target and is not part of the census. Every other answer, an
        // incomplete or malformed one included, still invalidates the whole preparation.
        let inventories = try trackIndices.map(inventoryRead).filter { !isTypedBindingRefusal($0) }
        guard let params = validatedPluginReadProbeParams(from: inventories) else {
            throw QualificationTransportError.protocolViolation(
                "plugin_read_probe_inventory: response was malformed, incomplete, or not current"
            )
        }
        return params
    }

    /// Warm the candidate's read cache once before any requested Mixer or plug-in probe. A failed
    /// refresh is shared evidence for every dependent read and must not be replaced by a later
    /// operation refusal. Plug-in discovery remains owned by tracks plus plug-in inventories.
    static func prepareRequestedReadProbeParams(
        requestedMixerReads: Set<OperationID>,
        requestedPluginReads: Set<OperationID>,
        refresh: (TimeInterval) throws -> (text: String, isError: Bool),
        pluginPreparation: () throws -> [OperationID: [String: Any]]
    ) -> (params: [OperationID: [String: Any]], failures: [OperationID: String]) {
        let requestedReads = requestedMixerReads.union(requestedPluginReads)
        guard !requestedReads.isEmpty else { return ([:], [:]) }

        do {
            let result = try refresh(try readProbeRefreshTimeout())
            guard !result.isError else {
                throw QualificationTransportError.protocolViolation(
                    "read_probe_refresh: tool returned isError")
            }
        } catch {
            let failure = observedFailureReason(
                from: error, during: "read-probe cache refresh")
            return (
                [:],
                Dictionary(uniqueKeysWithValues: requestedReads.map { ($0, failure) })
            )
        }

        guard !requestedPluginReads.isEmpty else { return ([:], [:]) }
        do {
            return (try pluginPreparation(), [:])
        } catch {
            let failure = observedFailureReason(
                from: error, during: "plug-in read-probe preparation")
            return (
                [:],
                Dictionary(uniqueKeysWithValues: requestedPluginReads.map { ($0, failure) })
            )
        }
    }

    /// Plug-in references are request-scoped observations. A prior probe can navigate or open an
    /// editor, so the sweep must not reuse an `ins_` reference captured before that operation.
    /// Remove every earlier plug-in authority before asking for the next complete live census;
    /// malformed discovery therefore cannot fall back to a stale target.
    static func refreshPluginReadProbeParams(
        for operation: OperationID,
        preparedReadParams: inout [OperationID: [String: Any]],
        refresh: () throws -> (receipt: QualificationPluginReadRefreshReceipt?, isError: Bool),
        pluginPreparation: () throws -> [OperationID: [String: Any]]
    ) -> String? {
        guard pluginReadProbeOperationIDs.contains(operation) else { return nil }
        for operationID in pluginReadProbeOperationIDs {
            preparedReadParams.removeValue(forKey: operationID)
        }
        do {
            let result = try refresh()
            guard !result.isError else {
                throw QualificationTransportError.protocolViolation(
                    "plugin_read_probe_refresh: tool returned isError"
                )
            }
            guard result.receipt?.provesFreshTracks == true else {
                throw QualificationTransportError.protocolViolation(
                    "plugin_read_probe_refresh: receipt did not prove a poller-applied tracks advance"
                )
            }
        } catch {
            return observedFailureReason(
                from: error,
                during: "fresh plug-in read-probe refresh"
            )
        }
        do {
            let current = try pluginPreparation()
            for (operationID, params) in current where pluginReadProbeOperationIDs.contains(operationID) {
                preparedReadParams[operationID] = params
            }
            return nil
        } catch {
            return observedFailureReason(
                from: error,
                during: "fresh plug-in read-probe preparation"
            )
        }
    }

    /// A read that opened an editor owns its cleanup. Do not let a semantically valid value count
    /// as qualification evidence while that exact operation reports the editor still present or
    /// its absence unobserved. Reused caller-owned editors have no cleanup authority and are not
    /// reclassified here; the product's strict wrong-header refusal remains the deciding guard.
    static func pluginReadProbeCleanupFailure(responseData: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              object["state"] as? String == "A" else { return nil }
        func ownedCleanupFailed(_ response: [String: Any]) -> Bool {
            guard response["state"] as? String == "A",
                  response["opener_action_attempted"] as? Bool == true else { return false }
            return response["editor_close_observed"] as? Bool != true
                || response["editor_cleanup_unobserved"] as? Bool == true
                || response["editor_still_open"] as? Bool == true
        }
        if ownedCleanupFailed(object) {
            return "plug-in read-probe response did not prove exact editor cleanup"
        }
        guard object["operation"] as? String == "logic_plugins.plan_parameter_changes",
              let entries = object["entries"] as? [[String: Any]] else { return nil }
        for entry in entries {
            guard let observations = entry["read_observations"] as? [[String: Any]] else {
                continue
            }
            for observation in observations {
                guard let bookend = observation["bookend"] as? String,
                      (bookend == "initial" || bookend == "final"),
                      let response = observation["response"] as? [String: Any],
                      ownedCleanupFailed(response) else { continue }
                return "plug-in read-probe nested \(bookend) response did not prove exact editor cleanup"
            }
        }
        return nil
    }

    /// Mixer read operations can spend longer navigating than the resource freshness window.
    /// Refresh immediately before their independent resource read, while leaving every freshness
    /// and semantic validator unchanged. A refused refresh cannot be followed by a read whose old
    /// cache bytes would be mistaken for evidence from this operation.
    static func independentResourceReadback(
        source: String,
        nextRequestID: inout Int,
        refresh: (Int, TimeInterval) throws -> (text: String, isError: Bool),
        read: (Int) throws -> Data
    ) throws -> Data {
        if source == "logic://mixer" {
            let timeout = try readProbeRefreshTimeout()
            let refreshID = nextRequestID
            nextRequestID += 1
            let result = try refresh(refreshID, timeout)
            guard !result.isError else {
                throw QualificationTransportError.protocolViolation(
                    "independent_readback_refresh: tool returned isError")
            }
        }
        let readID = nextRequestID
        nextRequestID += 1
        return try read(readID)
    }

    /// Inventory accepts Arrange track ids, not Mixer strip ordinals. Only a current native track
    /// read grants that scan range; project-file placeholders and duplicate ids cannot safely
    /// address the live surface.
    static func validatedPluginInventoryTrackIndices(from tracksData: Data) -> [Int]? {
        guard let envelope = try? JSONSerialization.jsonObject(with: tracksData) as? [String: Any],
              envelope["source"] as? String == "ax_live",
              envelope["readable"] as? Bool == true,
              let tracks = envelope["data"] as? [[String: Any]] else { return nil }
        var ids: [Int] = []
        for track in tracks {
            guard let id = track["id"] as? Int, id >= 0,
                  let reference = track["track_ref"] as? String,
                  reference.hasPrefix("trk_"), reference.count > 4 else { return nil }
            ids.append(id)
        }
        guard Set(ids).count == ids.count else { return nil }
        return ids.sorted()
    }

    static func pluginInventoryTrackIndices(from tracksData: Data) -> [Int] {
        validatedPluginInventoryTrackIndices(from: tracksData) ?? []
    }

    private static func pluginParameterIsReadable(_ parameter: StockPluginParameterMetadata) -> Bool {
        if parameter.readbackMethod == "ax_slider_axvalue" {
            return parameter.axDescription != nil
        }
        if parameter.readbackMethod == "ax_controls_view_checkbox_value" {
            return parameter.controlsViewControlRole == "AXCheckBox"
                && parameter.controlsViewRowLabel != nil
        }
        return ControlsViewParameterReader.kind(for: parameter) != nil
    }

    private static func pluginParameterIsPlanReadable(_ parameter: StockPluginParameterMetadata) -> Bool {
        let directSlider = parameter.readbackMethod == "ax_slider_axvalue"
            && parameter.axDescription != nil
        let controlsViewSlider = parameter.readbackMethod == "ax_controls_view_slider_display"
            && parameter.controlsViewControlRole == "AXSlider"
            && parameter.controlsViewRowLabel != nil
        let checkbox = parameter.readbackMethod == "ax_controls_view_checkbox_value"
            && parameter.controlsViewControlRole == "AXCheckBox"
            && parameter.controlsViewRowLabel != nil
        return (directSlider || controlsViewSlider || checkbox)
            && parameter.unit != nil
            && (parameter.readbackUnit ?? parameter.unit) == parameter.unit
    }

    private static func qualificationPlanValue(for parameter: StockPluginParameterMetadata) -> Any? {
        if parameter.unit == "boolean" { return false }
        guard let range = parameter.valueRange,
              range.min.isFinite, range.max.isFinite, range.min <= range.max else { return nil }
        let value = range.defaultValue ?? (range.min + (range.max - range.min) / 2)
        return value.isFinite && value >= range.min && value <= range.max ? value : nil
    }

    static func probeParams(
        for spec: OperationSpec,
        traceID: String,
        sessionSnapshotID: String? = nil,
        preparedReadParams: [OperationID: [String: Any]] = [:]
    ) -> [String: Any] {
        if spec.mutability == .mutating {
            return ["__adr001b_no_write_probe": true]
        }
        if let prepared = preparedReadParams[spec.id] {
            return prepared
        }
        switch spec.id {
        case .systemListRecentTraces:
            return ["limit": 10]
        case .systemGetTrace:
            return ["trace_id": traceID]
        case .systemClearTraces:
            return ["confirmed": true]
        case .systemHelp:
            return ["category": "system"]
        case .systemSagaPreflight:
            return ["idempotency_key": Self.sagaProbeIdempotencyKey, "steps": []]
        case .systemSagaStatus:
            return ["idempotency_key": Self.sagaProbeIdempotencyKey]

        // #373 Phase A established the semantic oracle surface. These probes provide documented,
        // deterministic inputs without weakening any operation's validation.
        case .tracksResolvePath:
            // A LIBRARY path classifier, not a filesystem one. Its oracle accepts either contract:
            // a hit must name `matchedPath` and classify the node, a miss must say why. This path
            // is a deterministic MISS, chosen on purpose -- a hit depends on what patches the
            // machine happens to have installed, and a gate whose result varies by host is not a
            // gate. The limitation is real and stated: the HIT branch stays unexercised here, and
            // covering it needs a fixture library rather than a different string.
            return ["path": "__qualification_probe__/definitely-absent"]
        case .audioAnalyzeFile:
            // The oracle requires `verification.status ∈ {pass, warn}` -- a `fail` arrives with
            // isError and is classified before the oracle runs, so accepting it could only launder
            // a failed analysis into a semantic pass. That means a REAL, analysable file.
            //
            // A macOS system sound rather than a committed fixture, and the trade is deliberate:
            // a repo fixture is repo-controlled but the binary has no way to locate it at run time,
            // which would need a new option threaded through the transport. This file is externally
            // owned, which is the weaker guarantee -- but if it ever disappears, `analyze_file`
            // returns its typed refusal and the case defers exactly as it does today. The downside
            // is the current state, so this cannot regress anything.
            //
            // Measured: 1.502 s, 48 kHz, `verification.status == "pass"`.
            return ["path": Self.qualificationAudioProbePath]
        case .audioAnalyzeSpectrum:
            // The spectral commands share the same documented non-empty audio path precondition
            // as `analyze_file`. Reusing the measured system sound exercises the real analysis
            // path; omitting it merely tests that the dispatcher refuses missing input.
            return ["path": Self.qualificationAudioProbePath]
        case .audioCompareSpectra:
            // Same-file comparison exercises the shipped reader without editing either input.
            // This supplies missing inputs; the shape-only oracle gains no numerical authority.
            return ["before_path": Self.qualificationAudioProbePath,
                    "after_path": Self.qualificationAudioProbePath]
        case .audioRecommendCompressor:
            return ["path": Self.qualificationAudioProbePath]
        case .audioRecommendEQ:
            // Ping's measured level confidence is 0.538. Its default 0.6 recommendation threshold
            // correctly returns the safe `level_below_minimum` branch, but this probe needs to
            // exercise the recommendation branch and its semantic constraints. 0.5 is still a
            // caller-supplied, finite documented value, not a change to the operation's policy.
            return ["path": Self.qualificationAudioProbePath, "minimum_level": 0.5]
        case .projectExportPlan:
            // A DRY RUN whose oracle allows `status ∈ {planned, degraded}`. An absent project is
            // honestly `degraded` and still returns a complete, schema-valid manifest, so the probe
            // needs no fixture project and no path that varies by host. `output_root` is required
            // too -- omitting it refuses with `output_root must be an absolute local path`, which
            // is why supplying only `project` still failed.
            return [
                "project": "/__qualification_probe__/absent.logicx",
                "output_root": "/tmp",
            ]
        case .projectOrganizePlan:
            // #1688: plans over the handle this subprocess's own inspect_session returned.
            guard let sessionSnapshotID else { return [:] }
            return ["snapshot_id": sessionSnapshotID]
        case .projectPlanSessionRepair:
            // #966. The planner reads a RETAINED inspection, so `{}` could only ever be refused.
            // `sessionSnapshotID` is the handle this subprocess's own `inspect_session` returned
            // just before, and the empty approved policy asks for no change: the read-only draft
            // path runs end to end. With no handle the probe sends none and the refusal stays
            // the failure it is.
            guard let sessionSnapshotID else { return [:] }
            return [
                "snapshot_id": sessionSnapshotID,
                "policy": [
                    "schema": ProjectSessionAudit.intentPolicySchema,
                    "targets": [] as [Any], "roles": [] as [Any], "outputs": [] as [Any],
                ] as [String: Any],
            ]
        case .pluginsGetInventory:
            // Track 0 exists whenever a project does: `project.new` reports
            // `mandatory_track_created`. On a projectless Logic this still returns a typed refusal
            // rather than the bare `invalid_params` an absent parameter produced.
            return ["track": 0]

        default:
            return [:]
        }
    }

    static func coreMIDIPortReadback() throws -> Data {
        struct Listing: Encodable {
            let sources: [String]
            let destinations: [String]
        }

        func endpointName(_ endpoint: MIDIEndpointRef, kind: String, index: Int) throws -> String {
            guard endpoint != 0 else {
                throw QualificationTransportError.protocolViolation(
                    "host_coremidi_readback: missing \(kind) endpoint at index \(index)"
                )
            }
            for property in [kMIDIPropertyDisplayName, kMIDIPropertyName] {
                var value: Unmanaged<CFString>?
                if MIDIObjectGetStringProperty(endpoint, property, &value) == noErr,
                   let name = value?.takeRetainedValue() as String? {
                    return name
                }
            }
            throw QualificationTransportError.protocolViolation(
                "host_coremidi_readback: unnamed \(kind) endpoint at index \(index)"
            )
        }

        func endpointNames(
            count: Int,
            kind: String,
            getter: (Int) -> MIDIEndpointRef
        ) throws -> [String] {
            try (0..<count).map { index in
                try endpointName(getter(index), kind: kind, index: index)
            }
        }

        let listing = Listing(
            sources: try endpointNames(
                count: MIDIGetNumberOfSources(), kind: "source", getter: MIDIGetSource
            ),
            destinations: try endpointNames(
                count: MIDIGetNumberOfDestinations(), kind: "destination",
                getter: MIDIGetDestination
            )
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(listing)
    }

    static func readbackSource(for spec: OperationSpec) -> String {
        // These existing recipes mutate and restore the exact track scalar. Their final
        // independent read must use that same surface, not require a separately visible Mixer.
        if valueRestoreReadbackField[spec.id] != nil { return "logic://tracks" }
        switch spec.tool {
        case .logicTransport:
            return "logic://transport/state"
        case .logicMixer, .logicPlugins:
            return "logic://mixer"
        case .logicNavigate:
            // `goto_bar` moves the playhead and its recipe restores it, both read from the
            // transport resource. The marker list is not what it changes, and a passive read of
            // it refuses (`marker_list_not_open`) whenever no Marker List is open, which left
            // the cycle's verified restore unable to be credited (measured on Logic 13).
            if spec.id == .navigateGotoBar { return "logic://transport/state" }
            return "logic://markers"
        case .logicEdit:
            return "logic://tracks"
        case .logicProject:
            switch spec.id {
            case .projectGetRegions:
                return "logic://tracks"
            case .projectAudit:
                return "logic://project/audit"
            case .projectCleanupPlan, .projectCleanupApply:
                return "logic://project/cleanup-plan"
            default:
                return "logic://project/info"
            }
        case .logicMidi:
            if spec.id == .midiListPorts {
                return QualificationSemanticReadbackValidator.coreMIDIPortReadbackSource
            }
            return "logic://midi/ports"
        case .logicTracks:
            switch spec.id {
            case .tracksListLibrary:
                return QualificationSemanticReadbackValidator.libraryPanelReadbackSource
            case .tracksScanLibrary, .tracksResolvePath, .tracksScanPluginPresets:
                return "logic://library/inventory"
            default:
                return "logic://tracks"
            }
        case .logicAudio:
            return "logic://system/health"
        case .logicSystem:
            switch spec.id {
            case .systemListRecentTraces, .systemGetTrace, .systemClearTraces, .systemHelp:
                return "logic://system/operations"
            default:
                return "logic://system/health"
            }
        }
    }

    static func observedFailureReason(
        from error: Error,
        during observation: String
    ) -> String {
        if let transportError = error as? QualificationTransportError,
           case .requestTimeout = transportError {
            return "\(observation) timeout: \(error)"
        }
        return "\(observation) failed: \(error)"
    }

    private func resourceReadback(
        _ session: QualificationSubprocessSession,
        id: Int,
        uri: String,
        phase: String
    ) throws -> Data {
        let result: ResourceReadResult = try session.request(
            id: id,
            method: "resources/read",
            params: ["uri": uri],
            phase: phase
        )
        guard let content = result.contents.first,
              content.uri == uri,
              let text = content.text else {
            throw QualificationTransportError.protocolViolation("\(phase): missing readback content")
        }
        return Data(text.utf8)
    }

    private func negative(
        _ session: QualificationSubprocessSession,
        id: Int
    ) throws -> (toolIsError: Bool, body: NegativeResult, text: String) {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_tracks",
                "arguments": [
                    "command": "rename",
                    "params": ["track_index": 1],
                ],
            ],
            phase: "negative_failclosed"
        )
        let text = try result.text(phase: "negative_failclosed")
        let body: NegativeResult = try Self.decodeInner(
            text,
            phase: "negative_failclosed"
        )
        return (result.isError == true, body, text)
    }

    /// Seed a saga journal record under the key `probeParams` hands `system.saga_status`.
    ///
    /// Deliberately tolerant: the qualification must not fail because a SETUP step did not take.
    /// If this does not land, `saga_status` reports `element_not_found` and defers exactly as it
    /// did before -- the downside is the previous behaviour, so the seed cannot make things worse.
    @discardableResult
    private func sagaSeed(
        _ session: QualificationSubprocessSession,
        id: Int
    ) throws -> Bool {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_system",
                "arguments": [
                    "command": "saga_execute",
                    "params": [
                        "idempotency_key": Self.sagaProbeIdempotencyKey,
                        "steps": [] as [Any],
                    ],
                ],
            ],
            phase: "saga_seed"
        )
        return result.isError == true
    }

    private func traceSeed(
        _ session: QualificationSubprocessSession,
        id: Int
    ) throws -> (toolIsError: Bool, body: OperationProbeResult, text: String) {
        let result: ToolCallResult = try session.request(
            id: id,
            method: "tools/call",
            params: [
                "name": "logic_system",
                "arguments": [
                    "command": "saga_execute",
                    "params": [:] as [String: Any],
                ],
            ],
            phase: "trace_seed"
        )
        let text = try result.text(phase: "trace_seed")
        let body: OperationProbeResult = try Self.decodeInner(text, phase: "trace_seed")
        guard result.isError == true,
              body.state == "C",
              body.error == "invalid_params",
              body.writeAttempted == false else {
            throw QualificationTransportError.protocolViolation(
                "trace_seed: expected typed zero-write refusal"
            )
        }
        return (true, body, text)
    }

    /// #966: the handle the planner probe plans over, taken from request-owned `inspect_session`
    /// in the same subprocess. Only the handle is read; whether it was retained is the planner's
    /// to answer, and its refusal for an unsaved project is classified where refusals are.
    private func sessionInspectionSeed(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        purpose: SessionInspectionSeedPurpose
    ) throws -> String {
        try sessionInspectionSeedPayload(session, startingAt: id, purpose: purpose).snapshotID
    }

    private func sessionInspectionSeedPayload(
        _ session: QualificationSubprocessSession,
        startingAt id: Int,
        purpose: SessionInspectionSeedPurpose
    ) throws -> SessionInspectionSeedPayload {
        guard let inspect = OperationRegistry.specs.first(where: { $0.id == .projectInspectSession }) else {
            throw QualificationTransportError.protocolViolation("session_inspection_seed: no inspect_session operation")
        }
        let requestParams = Self.sessionInspectionSeedRequestParams(for: purpose)
        return try Self.sessionInspectionSeedPayload(startingAt: id, purpose: purpose) { requestID, phase in
            let result: ToolCallResult = try session.request(
                id: requestID,
                method: "tools/call",
                params: [
                    "name": inspect.tool.rawValue,
                    "arguments": [
                        "command": inspect.command,
                        "params": requestParams,
                    ],
                ],
                phase: phase,
                timeout: Self.operationRequestTimeout(for: inspect)
            )
            return (result.isError, try result.text(phase: phase))
        }
    }

    /// Startup feedback can invalidate a genuine fresh read's strict cache boundary.
    /// Keep that refusal and perform at most one entirely new read; never accept its
    /// old rows, refresh the boundary around them, navigate, or retry a write/timeout.
    static func sessionInspectionSeed(
        startingAt id: Int,
        purpose: SessionInspectionSeedPurpose,
        request: (Int, String) throws -> (isError: Bool?, text: String)
    ) throws -> String {
        try sessionInspectionSeedPayload(startingAt: id, purpose: purpose, request: request).snapshotID
    }

    private static func sessionInspectionSeedPayload(
        startingAt id: Int,
        purpose: SessionInspectionSeedPurpose,
        request: (Int, String) throws -> (isError: Bool?, text: String)
    ) throws -> SessionInspectionSeedPayload {
        for attempt in 0..<purpose.maximumAttempts {
            let phase = attempt == 0 ? "session_inspection_seed" : "session_inspection_seed_retry"
            let result = try request(id + attempt, phase)
            if result.isError == true {
                if attempt == 0,
                   let refusal = try? JSONDecoder().decode(SessionSeedReadRefusal.self, from: Data(result.text.utf8)),
                   refusal.permitsFreshReadRetry { continue }
                throw QualificationTransportError.protocolViolation("\(phase): tool returned isError")
            }
            let seed: SessionInspectionSeed = try decodeInner(result.text, phase: phase)
            guard !seed.snapshotID.isEmpty else {
                throw QualificationTransportError.protocolViolation("\(phase): empty snapshot_id")
            }
            return SessionInspectionSeedPayload(
                snapshotID: seed.snapshotID,
                responseData: Data(result.text.utf8)
            )
        }
        throw QualificationTransportError.protocolViolation("session_inspection_seed: no successful fresh read")
    }

    private struct SessionSeedReadRefusal: Decodable {
        struct Effects: Decodable {
            let attempted: [String]
            let changed: [String]
            let navigationPerformed: Bool
            let restoration: String
            let reason: String?
            enum CodingKeys: String, CodingKey {
                case attempted, changed, restoration, reason
                case navigationPerformed = "navigation_performed"
            }
        }
        let state: String
        let success: Bool
        let error: String
        let writeAttempted: Bool
        let navigationPerformed: Bool
        let effects: Effects
        let snapshotID: String?
        enum CodingKeys: String, CodingKey {
            case state, success, error
            case writeAttempted = "write_attempted"
            case navigationPerformed = "navigation_performed"
            case effects = "ui_effects"
            case snapshotID = "snapshot_id"
        }
        var permitsFreshReadRetry: Bool {
            state == "C" && !success && error == "readback_unavailable"
                && !writeAttempted && !navigationPerformed && snapshotID == nil
                && effects.attempted.isEmpty && effects.changed.isEmpty
                && !effects.navigationPerformed && effects.restoration == "not_applicable"
                && effects.reason == nil
        }
    }

    private struct SessionInspectionSeed: Decodable {
        let snapshotID: String
        enum CodingKeys: String, CodingKey { case snapshotID = "snapshot_id" }
    }

    private struct SessionInspectionSeedPayload: Sendable {
        let snapshotID: String
        let responseData: Data
    }

    private static func decodeInner<Value: Decodable>(
        _ text: String,
        phase: String
    ) throws -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: Data(text.utf8))
        } catch {
            throw QualificationTransportError.protocolViolation("\(phase): invalid typed JSON")
        }
    }

    private static func stableHealthData(_ text: String, phase: String) throws -> Data {
        guard var object = try jsonObject(text, phase: phase) as? [String: Any] else {
            throw QualificationTransportError.protocolViolation("\(phase): health is not an object")
        }
        object.removeValue(forKey: "process")
        if var cache = object["cache"] as? [String: Any] {
            cache.removeValue(forKey: "transport_age_sec")
            object["cache"] = cache
        }
        if var mcu = object["mcu"] as? [String: Any] {
            mcu.removeValue(forKey: "last_feedback_at")
            mcu.removeValue(forKey: "feedback_stale")
            object["mcu"] = mcu
        }
        if let channels = object["channels"] as? [[String: Any]] {
            object["channels"] = channels.map { channel in
                var stable = channel
                stable.removeValue(forKey: "latency_ms")
                return stable
            }
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func stableCatalogData(_ text: String, phase: String) throws -> Data {
        guard var object = try jsonObject(text, phase: phase) as? [String: Any] else {
            throw QualificationTransportError.protocolViolation("\(phase): catalog is not an object")
        }
        object.removeValue(forKey: "generated_at")
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func jsonObject(_ text: String, phase: String) throws -> Any {
        do {
            return try JSONSerialization.jsonObject(with: Data(text.utf8))
        } catch {
            throw QualificationTransportError.protocolViolation("\(phase): invalid JSON")
        }
    }
}

private struct InitializeResult: Decodable {
    struct ServerInfo: Decodable {
        let name: String
        let version: String
    }

    let protocolVersion: String
    let serverInfo: ServerInfo
}

private struct ToolCallResult: Decodable {
    struct Content: Decodable {
        let type: String
        let text: String?
    }

    let content: [Content]
    let isError: Bool?
    let structuredContent: Value?

    var pluginReadRefreshReceipt: QualificationPluginReadRefreshReceipt? {
        guard let object = structuredContent?.objectValue,
              let source = object["source"]?.stringValue,
              let refreshed = object["refreshed"]?.boolValue,
              let changed = object["changed_sections"]?.arrayValue,
              changed.allSatisfy({ $0.stringValue != nil }) else { return nil }
        return QualificationPluginReadRefreshReceipt(
            source: source,
            refreshed: refreshed,
            changedSections: Set(changed.compactMap { $0.stringValue })
        )
    }

    func text(phase: String) throws -> String {
        guard let content = content.first(where: { $0.type == "text" }),
              let text = content.text else {
            throw QualificationTransportError.protocolViolation("\(phase): missing text content")
        }
        return text
    }
}

private struct ResourceReadResult: Decodable {
    struct Content: Decodable {
        let uri: String
        let text: String?
    }

    let contents: [Content]
}

private struct HealthResult: Decodable, Equatable {
    struct VariantAvailability: Decodable, Equatable {
        let variant: String
        let bundleID: String
        let installed: Bool
        let running: Bool

        enum CodingKeys: String, CodingKey {
            case variant
            case bundleID = "bundle_id"
            case installed
            case running
        }
    }

    let logicProRunning: Bool
    let logicProVersion: String
    let logicProBundleID: String
    let logicProVariant: String
    let logicProUILocale: String
    let processMetadataResolved: Bool
    let variants: [VariantAvailability]

    enum CodingKeys: String, CodingKey {
        case logicProRunning = "logic_pro_running"
        case logicProVersion = "logic_pro_version"
        case logicProBundleID = "logic_pro_bundle_id"
        case logicProVariant = "logic_pro_variant"
        case logicProUILocale = "logic_pro_ui_locale"
        case processMetadataResolved = "process_metadata_resolved"
        case variants = "logic_pro_variants"
    }
}

private struct TraceListResult: Decodable {
    struct Trace: Decodable {
        let traceID: String
        let operationID: String
        let phaseCount: Int
        let readbackState: String?

        enum CodingKeys: String, CodingKey {
            case traceID = "trace_id"
            case operationID = "operation_id"
            case phaseCount = "phase_count"
            case readbackState = "readback_state"
        }
    }

    let traces: [Trace]
    let traceDisabled: Bool?

    enum CodingKeys: String, CodingKey {
        case traces
        case traceDisabled = "trace_disabled"
    }
}

private struct TraceDetailResult: Decodable {
    struct Event: Decodable {
        let phase: String
    }

    let traceID: String
    let operationID: String
    let events: [Event]

    enum CodingKeys: String, CodingKey {
        case traceID = "trace_id"
        case operationID = "operation_id"
        case events
    }
}

private struct OperationProbeResult: Decodable {
    let state: String?
    let error: String?
    let hint: String?
    let reason: String?
    let writeAttempted: Bool?
    let rowSelectionWriteAttempted: Bool?
    let rowSelectionRestored: Bool?
    let traceID: String?

    enum CodingKeys: String, CodingKey {
        case state
        case error
        case hint
        case reason
        case writeAttempted = "write_attempted"
        case rowSelectionWriteAttempted = "row_selection_write_attempted"
        case rowSelectionRestored = "row_selection_restored"
        case traceID = "trace_id"
    }
}

private struct NegativeResult: Decodable {
    let state: String
    let error: String
    let writeAttempted: Bool

    enum CodingKeys: String, CodingKey {
        case state
        case error
        case writeAttempted = "write_attempted"
    }
}

private struct RPCResponse<Result: Decodable>: Decodable {
    struct RPCError: Decodable {
        let code: Int
        let message: String
    }

    let jsonrpc: String
    let id: Int
    let result: Result?
    let error: RPCError?
}


/// One `read(2)` on a descriptor, without Foundation's exceptions and without its blocking.
///
/// #843. Two Foundation APIs were tried here and both are wrong for a pipe carrying small frames:
///
///   * `availableData` returns what is there, which is the right SHAPE, but it raises an
///     Objective-C `NSFileHandleOperationException` when the descriptor goes bad — and a Swift
///     `catch` cannot see one, so it unwinds past the handler and kills the process.
///   * `read(upToCount:)` throws a Swift error like it should, but it WAITS for the count. Measured
///     2026-09-09: swapping it in made the qualification transport time out on its handshake, a
///     small frame that never fills a 64 KiB request. The suite went from 27 seconds green to a
///     45-second `timeout:handshake`.
///
/// POSIX `read` has both properties: it returns whatever is available, and it reports failure
/// through the return value rather than by unwinding. `EINTR` is retried; anything else is an
/// error the caller can route. Zero bytes means end of file, exactly as an empty `Data` did.
///
/// #947. The descriptor comes in as a number, read from its `FileHandle` once before any reader
/// starts, because `fileDescriptor` raises the same uncatchable exception on a closed handle, and
/// the shutdown path used to close these handles under a running reader. `stop` replaces that
/// close. It becomes readable when shutdown gives up waiting for end of file, and `poll(2)` waits
/// on it beside the stream, so the reader leaves without anyone closing its descriptor. Closing it
/// would not be safe even without the exception: the number goes back to the process and the next
/// `open` can receive it, and a reader still looping would then read another file's bytes.
private func readAvailable(_ descriptor: Int32, stop: Int32, upTo limit: Int = 64 * 1024) throws -> Data {
    var buffer = [UInt8](repeating: 0, count: limit)
    while true {
        var ready = [
            pollfd(fd: stop, events: Int16(POLLIN), revents: 0),
            pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
        ]
        if poll(&ready, 2, -1) < 0 {
            if errno == EINTR { continue }
            throw QualificationTransportError.malformedFrame("poll failed on fd \(descriptor): errno \(errno)")
        }
        // Stop first: a writer that never pauses keeps the stream readable, and a reader that
        // looked at the stream first would never see the stop.
        if ready[0].revents != 0 {
            throw QualificationTransportError.malformedFrame(
                "read on fd \(descriptor) stopped at shutdown before end of file")
        }
        let n = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, limit) }
        if n >= 0 { return Data(buffer.prefix(n)) }
        if errno == EINTR { continue }
        throw QualificationTransportError.malformedFrame("read failed on fd \(descriptor): errno \(errno)")
    }
}

/// #947. How shutdown stops the pipe readers without closing their descriptors: a pipe of its own.
/// One byte written makes its read end readable, and nothing ever reads that byte, so every reader
/// polling it sees the stop, however late it looks.
private final class QualificationReaderStop: @unchecked Sendable {
    let descriptor: Int32
    private let writeEnd: Int32

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else {
            throw QualificationTransportError.launchFailed("reader stop pipe: errno \(errno)")
        }
        // Not the child's to inherit. Its own pipes are the only descriptors it should hold.
        _ = fcntl(ends[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
        descriptor = ends[0]
        writeEnd = ends[1]
    }

    func stop() {
        var byte: UInt8 = 1
        _ = Darwin.write(writeEnd, &byte, 1)
    }

    deinit {
        Darwin.close(descriptor)
        Darwin.close(writeEnd)
    }
}

final class QualificationSubprocessSession: @unchecked Sendable {
    struct ShutdownOutcome {
        let status: Int32
        let forced: Bool
    }

    private let request: QualificationDriveRequest
    private let requestTimeout: TimeInterval
    private let shutdownGrace: TimeInterval
    private let process = Process()
    private let inputPipe = Pipe()
    private let outputPipe = Pipe()
    private let errorPipe = Pipe()
    private let frames = QualificationFrameQueue()
    private let stderr = QualificationStderrBuffer()
    private let readers = DispatchGroup()
    private var readerStop: QualificationReaderStop?
    private let exit = QualificationProcessExit()
    private let stateLock = NSLock()
    private var started = false
    private var shutdownOutcome: ShutdownOutcome?
    private var framesTranscript: [QualificationWireFrame] = []
    private var displayModeHold: String?

    init(
        request: QualificationDriveRequest,
        requestTimeout: TimeInterval,
        shutdownGrace: TimeInterval
    ) {
        self.request = request
        self.requestTimeout = requestTimeout
        self.shutdownGrace = shutdownGrace
    }

    var stderrTail: String { stderr.text }

    /// Once a display-mode switch was attempted and the original mode is not confirmed back, the
    /// bar is in a state nobody has read. Every later request is refused at the single place the
    /// session writes one, so nothing more reaches the candidate however the cycle that found this
    /// was caught. The first reason is kept.
    var displayModeHoldReason: String? { stateLock.withLock { displayModeHold } }

    func holdWrites(displayModeUnconfirmed detail: String) {
        stateLock.withLock { if displayModeHold == nil { displayModeHold = detail } }
    }

    var transcriptFrames: [QualificationWireFrame] {
        stateLock.withLock { framesTranscript }
    }

    func start() throws {
        guard FileManager.default.isExecutableFile(atPath: request.executableURL.path) else {
            throw QualificationTransportError.launchFailed("not executable: \(request.executableURL.path)")
        }
        try verifyExecutableIdentity()
        // #394: qualification now attests the SHIPPED DEFAULT for ADR-002
        // target_ref (default ON), not the `=0` kill-switch it used to pin. The
        // session-random target/trace IDs this surfaces are ID-normalized (made
        // cross-run stable in the ID dimension) by `QualificationTranscriptNormalizer`
        // at transcript-emit time. See `QualificationTransport.qualificationEnvironment`.
        let environment = QualificationTransport.qualificationEnvironment(
            base: request.environment
        )
        process.executableURL = request.executableURL.standardizedFileURL
        process.currentDirectoryURL = request.executableURL.deletingLastPathComponent()
        process.environment = environment
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        let stop = try QualificationReaderStop()
        exit.start(process)
        do {
            try process.run()
            try verifyExecutableIdentity()
        } catch {
            if process.isRunning { process.terminate() }
            throw QualificationTransportError.launchFailed(String(describing: error))
        }
        stateLock.lock()
        started = true
        readerStop = stop
        stateLock.unlock()
        startReaders(stop: stop)
    }

    private func verifyExecutableIdentity() throws {
        guard let expected = request.expectedExecutableSHA256 else { return }
        let data = try Data(contentsOf: request.executableURL, options: .mappedIfSafe)
        guard SupportBundleBuilder.sha256(data) == expected else {
            throw QualificationTransportError.launchFailed("qualification executable changed")
        }
    }

    func request<Result: Decodable>(
        id: Int,
        method: String,
        params: [String: Any],
        phase: String,
        timeout: TimeInterval? = nil
    ) throws -> Result {
        // Writing or resuming the caller must not start a fresh response budget.
        let deadline = DispatchTime.now() + (timeout ?? requestTimeout)
        try writeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ], direction: .request, operationID: phase)
        let data = try frames.response(id: id, phase: phase, deadline: deadline)
        record(direction: .response, operationID: phase, data: data)
        let response: RPCResponse<Result>
        do {
            response = try JSONDecoder().decode(RPCResponse<Result>.self, from: data)
        } catch {
            throw QualificationTransportError.protocolViolation("\(phase): invalid response shape")
        }
        guard response.jsonrpc == "2.0", response.id == id else {
            throw QualificationTransportError.protocolViolation("\(phase): mismatched JSON-RPC envelope")
        }
        if let error = response.error {
            throw QualificationTransportError.protocolViolation(
                "\(phase): rpc \(error.code) \(error.message)"
            )
        }
        guard let result = response.result else {
            throw QualificationTransportError.protocolViolation("\(phase): missing result")
        }
        return result
    }

    func notify(method: String) throws {
        try writeJSON(
            ["jsonrpc": "2.0", "method": method],
            direction: .notification,
            operationID: method
        )
    }

    func shutdown() throws -> ShutdownOutcome {
        stateLock.lock()
        if let shutdownOutcome {
            stateLock.unlock()
            return shutdownOutcome
        }
        let didStart = started
        let stop = readerStop
        stateLock.unlock()
        guard didStart else { return ShutdownOutcome(status: 0, forced: false) }

        try? inputPipe.fileHandleForWriting.close()
        var forced = false
        if !exit.wait(timeout: shutdownGrace) {
            forced = true
            process.terminate()
            if !exit.wait(timeout: shutdownGrace) {
                Darwin.kill(process.processIdentifier, SIGKILL)
                guard exit.wait(timeout: shutdownGrace) else {
                    throw QualificationTransportError.shutdownTimeout
                }
            }
        }
        if readers.wait(timeout: .now() + shutdownGrace) == .timedOut {
            // A process the server started can still hold the pipes open, so end of file may
            // never come. The readers are stopped, not closed under (#947, `readAvailable`).
            stop?.stop()
            guard readers.wait(timeout: .now() + shutdownGrace) == .success else {
                throw QualificationTransportError.shutdownTimeout
            }
        }
        let outcome = ShutdownOutcome(status: exit.status, forced: forced)
        stateLock.lock()
        shutdownOutcome = outcome
        stateLock.unlock()
        return outcome
    }

    private func writeJSON(
        _ object: [String: Any],
        direction: QualificationWireFrame.Direction,
        operationID: String
    ) throws {
        if let held = stateLock.withLock({ displayModeHold }) {
            throw QualificationTransportError.recoveryUnconfirmed(
                "\(held); no further request is sent (\(operationID))")
        }
        let data: Data
        do {
            var encoded = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            encoded.append(0x0A)
            data = encoded
        } catch {
            throw QualificationTransportError.protocolViolation("request encoding failed")
        }
        do {
            try inputPipe.fileHandleForWriting.write(contentsOf: data)
            record(direction: direction, operationID: operationID, data: data.dropLast())
        } catch {
            throw QualificationTransportError.closedPipe(phase: "write")
        }
    }

    private func record(
        direction: QualificationWireFrame.Direction,
        operationID: String,
        data: Data
    ) {
        stateLock.withLock {
            framesTranscript.append(QualificationWireFrame(
                sequence: framesTranscript.count,
                direction: direction,
                operationID: operationID,
                payload: String(decoding: data, as: UTF8.self)
            ))
        }
    }

    private func startReaders(stop: QualificationReaderStop) {
        // Each reader holds its handle, and the handle owns the descriptor, which stays open
        // until the last reader is done with it (#947).
        //
        // Each reader is a thread of its own, not a block on a global queue. A reader blocks for
        // as long as the server lives, and a block queued behind a saturated pool does not start,
        // so it never polls the stop either. Measured with the readers on global queues and the
        // test's 3 s grace: shutdown returned after 3.0 s with a free pool and timed out after
        // 6.0 s with a saturated one. On threads it returned after 3.0 s in both.
        let output = outputPipe.fileHandleForReading
        let outputDescriptor = output.fileDescriptor
        readers.enter()
        startReaderThread(named: "stdout", qualityOfService: .userInitiated) { [frames, readers, output, stop] in
            defer { readers.leave() }
            defer { withExtendedLifetime(output) {} }
            var pending = Data()
            do {
                while true {
                    let chunk = try readAvailable(outputDescriptor, stop: stop.descriptor)
                    guard !chunk.isEmpty else { break }
                    pending.append(chunk)
                    while let newline = pending.firstIndex(of: 0x0A) {
                        let line = Data(pending[..<newline])
                        pending.removeSubrange(...newline)
                        if !line.isEmpty {
                            try frames.append(line)
                        }
                    }
                    if pending.count > QualificationFrameQueue.maximumFrameBytes {
                        throw QualificationTransportError.malformedFrame("frame exceeds size limit")
                    }
                }
                if pending.isEmpty {
                    frames.finish()
                } else {
                    frames.fail(QualificationTransportError.malformedFrame("unterminated frame"))
                }
            } catch {
                frames.fail(error)
            }
        }

        let error = errorPipe.fileHandleForReading
        let errorDescriptor = error.fileDescriptor
        readers.enter()
        startReaderThread(named: "stderr", qualityOfService: .utility) { [stderr, readers, error, stop] in
            defer { readers.leave() }
            defer { withExtendedLifetime(error) {} }
            // The stdout reader at least LOOKED like it handled a bad descriptor. This one had no
            // `do`/`catch` at all. A stderr read that fails is not fatal to the run — the
            // diagnostic is truncated, not the transport — so it is recorded and the loop ends.
            do {
                while true {
                    let chunk = try readAvailable(errorDescriptor, stop: stop.descriptor)
                    guard !chunk.isEmpty else { break }
                    stderr.append(chunk)
                }
            } catch {
                stderr.append(Data(
                    "\n[qualification-transport] stderr capture ended early: \(error)\n".utf8))
            }
        }
    }

    private func startReaderThread(
        named name: String,
        qualityOfService: QualityOfService,
        _ body: @escaping @Sendable () -> Void
    ) {
        let thread = Thread(block: body)
        thread.name = "logic-pro-mcp.qualification.\(name)"
        thread.qualityOfService = qualityOfService
        thread.start()
    }
}

final class QualificationFrameQueue: @unchecked Sendable {
    static let maximumFrameBytes = 8 * 1024 * 1024

    private struct ReceivedFrame {
        let data: Data
        let receivedAt: DispatchTime
    }

    private let condition = NSCondition()
    private var responses: [Int: ReceivedFrame] = [:]
    private var terminalError: Error?
    private var finished = false

    func append(_ data: Data) throws {
        let receivedAt = DispatchTime.now()
        let object: [String: Any]
        do {
            guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw QualificationTransportError.malformedFrame("top-level frame is not an object")
            }
            object = decoded
        } catch let error as QualificationTransportError {
            fail(error)
            throw error
        } catch {
            let malformed = QualificationTransportError.malformedFrame("invalid JSON")
            fail(malformed)
            throw malformed
        }
        guard object["jsonrpc"] as? String == "2.0" else {
            let malformed = QualificationTransportError.malformedFrame("missing jsonrpc 2.0")
            fail(malformed)
            throw malformed
        }
        guard let number = object["id"] as? NSNumber else {
            return
        }
        condition.lock()
        responses[number.intValue] = ReceivedFrame(data: data, receivedAt: receivedAt)
        condition.broadcast()
        condition.unlock()
    }

    func response(id: Int, phase: String, deadline: DispatchTime) throws -> Data {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let response = responses.removeValue(forKey: id) {
                // A late frame can already be queued when a delayed waiter wakes.
                // Conversely, an on-time frame remains on time despite that delay.
                guard response.receivedAt < deadline else {
                    throw QualificationTransportError.requestTimeout(phase: phase)
                }
                return response.data
            }
            if let terminalError {
                throw terminalError
            }
            if finished {
                throw QualificationTransportError.closedPipe(phase: phase)
            }
            let now = DispatchTime.now()
            guard now < deadline else {
                throw QualificationTransportError.requestTimeout(phase: phase)
            }
            let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            _ = condition.wait(until: Date().addingTimeInterval(remaining))
        }
    }

    func finish() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    func fail(_ error: Error) {
        condition.lock()
        if terminalError == nil {
            terminalError = error
        }
        condition.broadcast()
        condition.unlock()
    }
}

private final class QualificationStderrBuffer: @unchecked Sendable {
    private static let maximumBytes = 64 * 1024
    private let lock = NSLock()
    private var data = Data()

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        if data.count > Self.maximumBytes {
            data.removeFirst(data.count - Self.maximumBytes)
        }
        lock.unlock()
    }
}

private final class QualificationProcessExit: @unchecked Sendable {
    private let condition = NSCondition()
    private var exited = false
    private(set) var status: Int32 = 0

    func start(_ process: Process) {
        process.terminationHandler = { [self] process in
            condition.lock()
            status = process.terminationStatus
            exited = true
            condition.broadcast()
            condition.unlock()
        }
    }

    func wait(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !exited {
            guard condition.wait(until: deadline) else { return exited }
        }
        return true
    }
}
