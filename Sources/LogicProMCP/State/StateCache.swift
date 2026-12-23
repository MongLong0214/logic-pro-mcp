import Foundation

/// Thread-safe in-memory cache for Logic Pro project state.
/// Read by tools for instant response; written by the StatePoller.
actor StateCache {
    /// Retained reports are historical observations, not current-state assertions. They do not
    /// refresh on lookup and cannot be looked up in a different cache or project epoch.
    static let sessionCaptureLimit = 8
    static let sessionCaptureByteLimit = 2 * 1024 * 1024
    static let sessionCaptureLifetimeSeconds = 60
    static let sessionCaptureLifetime: Duration = .seconds(sessionCaptureLifetimeSeconds)
    private struct RetainedSessionReport: Sendable {
        let id: String
        let json: String
        let projectEpoch: UInt64
        let projectPath: String?
        let hasDocument: Bool
        let capture: SessionPopulationObservation.Capture?
        let request: SessionPopulationObservation.Request?
        let expiresAt: ContinuousClock.Instant
    }
    struct RetainedInspection: Sendable {
        let capture: SessionPopulationObservation.Capture
        let request: SessionPopulationObservation.Request
        let expiresAt: ContinuousClock.Instant
    }
    private struct RetainedRepairPlan: Sendable {
        let plan: ProjectSessionAudit.CanonicalRepairPlan
        let snapshotID: String
        let expiresAt: ContinuousClock.Instant
    }
    private var repairPlans: [RetainedRepairPlan] = []
    private struct InspectionContent: Encodable {
        let project: ProjectInfo
        let tracks: [TrackState]
        let strips: [ChannelStripState]
    }
    private var sessionReports: [RetainedSessionReport] = []
    private let sessionCaptureNow: @Sendable () -> ContinuousClock.Instant

    init(sessionCaptureNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.sessionCaptureNow = sessionCaptureNow
    }

    /// Names can repeat between documents; they cannot substitute for an observed bundle path.
    static func sessionReportHasBoundPath(_ path: String?) -> Bool {
        canonicalProjectPath(path) != nil
    }

    func retainSessionReport(id: String, json: String,
                             capturedEpoch: UInt64, capturedPath: String?,
                             capture: SessionPopulationObservation.Capture? = nil,
                             request: SessionPopulationObservation.Request? = nil,
                             stoppingWhen stop: @Sendable () -> Bool = { false }) -> Bool {
        guard !Task.isCancelled, !stop() else { return false }
        let now = sessionCaptureNow()
        sessionReports.removeAll { $0.expiresAt <= now || $0.projectEpoch != projectEpoch }
        guard Self.sessionReportHasBoundPath(capturedPath),
              json.utf8.count <= Self.sessionCaptureByteLimit,
              capturedEpoch == projectEpoch, capturedPath == project.filePath else { return false }
        // Native values preserve provenance fields deliberately omitted by Codable (for
        // example TrackState.liveIdentityBacked). Encoding here only measures bounded storage.
        if let capture {
            guard capture.captureID == id, capture.projectEpoch == capturedEpoch,
                  capture.project.filePath == capturedPath,
                  let data = try? JSONEncoder().encode(InspectionContent(
                    project: capture.project, tracks: capture.tracks, strips: capture.channelStrips)),
                  data.count + json.utf8.count <= Self.sessionCaptureByteLimit else { return false }
        }
        guard !Task.isCancelled, !stop() else { return false }
        if sessionReports.count == Self.sessionCaptureLimit { sessionReports.removeFirst() }
        sessionReports.append(RetainedSessionReport(
            id: id, json: json, projectEpoch: capturedEpoch, projectPath: capturedPath,
            hasDocument: hasDocument, capture: capture, request: request,
            expiresAt: now.advanced(by: Self.sessionCaptureLifetime)
        ))
        return true
    }

    func retainedSessionReport(id: String) -> String? {
        let now = sessionCaptureNow()
        sessionReports.removeAll {
            $0.expiresAt <= now || $0.projectEpoch != projectEpoch || $0.projectPath != project.filePath || $0.hasDocument != hasDocument
        }
        return sessionReports.first { $0.id == id }?.json
    }

    func retainedInspection(id: String) -> RetainedInspection? {
        guard retainedSessionReport(id: id) != nil,
              let report = sessionReports.first(where: { $0.id == id }),
              let capture = report.capture, let request = report.request else { return nil }
        return RetainedInspection(capture: capture, request: request, expiresAt: report.expiresAt)
    }

    /// Recover an actual prior own-gesture pair for this exact issued physical
    /// source. This is a historical tether, never current membership or write
    /// permission; the scalar operation must independently renew both ends.
    func retainedMixerAssociation(reference: TargetReference, source: AXMixerStripBinding.Binding,
                                  snapshot: TargetRegistrySnapshot) -> AccessibilityChannel.HeldSelectionAssociation.Pair? {
        let now = sessionCaptureNow()
        sessionReports.removeAll {
            $0.expiresAt <= now || $0.projectEpoch != projectEpoch || $0.projectPath != project.filePath || $0.hasDocument != hasDocument
        }
        var result: AccessibilityChannel.HeldSelectionAssociation.Pair?
        for report in sessionReports {
            guard let capture = report.capture, capture.targetSnapshot == snapshot,
                  capture.before == capture.after, capture.referencesEnabled, !capture.referencesStale,
                  let population = capture.freshPopulation, population.stable,
                  population.uiEffects.restoration == "restored" else { continue }
            let rows = capture.channelStrips.indices.filter {
                capture.mixerReference(at: $0) == reference && capture.channelStrips[$0].physicalBinding?.matches(source) == true
            }
            guard rows.count == 1 else { continue }
            let pairs = population.selectionAssociations.filter { $0.strip.matches(source) }
            guard pairs.count == 1, let pair = pairs.first,
                  population.selectionAssociations.filter({ $0.track.matches(pair.track) }).count == 1 else { return nil }
            if let result, !result.track.matches(pair.track) { return nil }
            result = pair
        }
        return result
    }

    /// An Arrange reference cannot address a Mixer ordinal. Retain only the
    /// actual issued header's unique own-gesture physical pair; the writer
    /// still revalidates current CF membership before every action.
    func retainedTrackMixerAssociation(reference: TargetReference, track: AXTrackBinding.Binding,
                                       snapshot: TargetRegistrySnapshot) -> AccessibilityChannel.HeldSelectionAssociation.Pair? {
        let now = sessionCaptureNow()
        sessionReports.removeAll {
            $0.expiresAt <= now || $0.projectEpoch != projectEpoch || $0.projectPath != project.filePath || $0.hasDocument != hasDocument
        }
        var result: AccessibilityChannel.HeldSelectionAssociation.Pair?
        for report in sessionReports {
            guard let capture = report.capture, capture.targetSnapshot == snapshot,
                  capture.before == capture.after, capture.referencesEnabled, !capture.referencesStale,
                  let issued = capture.issued, let population = capture.freshPopulation, population.stable,
                  population.uiEffects.restoration == "restored" else { continue }
            let tracks = TrackReferenceIssuance.liveInventory(capture.tracks)
            let rows = tracks.indices.filter {
                $0 < issued.byRow.count && issued.byRow[$0] == reference && tracks[$0].physicalBinding?.matches(track) == true
            }
            guard rows.count == 1 else { continue }
            let pairs = population.selectionAssociations.filter { $0.track.matches(track) }
            guard pairs.count == 1, let pair = pairs.first,
                  population.selectionAssociations.filter({ $0.strip.matches(pair.strip) }).count == 1,
                  capture.channelStrips.indices.filter({
                      capture.mixerReference(at: $0) != nil && capture.channelStrips[$0].physicalBinding?.matches(pair.strip) == true
                  }).count == 1 else { return nil }
            if let result, !result.strip.matches(pair.strip) { return nil }
            result = pair
        }
        return result
    }

    func inspectionIsCurrent(_ capture: SessionPopulationObservation.Capture) -> Bool {
        SessionPopulationObservation.captureMovementReason(capture: capture) == nil &&
            capture.after == captureBoundary(watching: SessionPopulationObservation.watchedSections)
    }

    func retainRepairPlan(_ plan: ProjectSessionAudit.CanonicalRepairPlan, snapshotID: String) -> Bool {
        guard let source = retainedInspection(id: snapshotID),
              plan.json.utf8.count <= Self.sessionCaptureByteLimit else { return false }
        let now = sessionCaptureNow()
        repairPlans.removeAll { $0.expiresAt <= now }
        if repairPlans.count == Self.sessionCaptureLimit { repairPlans.removeFirst() }
        repairPlans.append(RetainedRepairPlan(plan: plan, snapshotID: snapshotID,
            expiresAt: min(source.expiresAt, now.advanced(by: Self.sessionCaptureLifetime))))
        return true
    }

    func retainedRepairPlan(id: String, digest: String?) -> String? {
        let now = sessionCaptureNow()
        repairPlans.removeAll { $0.expiresAt <= now }
        guard let record = repairPlans.first(where: { $0.plan.id == id }),
              digest == nil || digest == record.plan.digest,
              retainedInspection(id: record.snapshotID) != nil else { return nil }
        return record.plan.json
    }

    func retainedRepairSource(id: String, digest: String) -> (ProjectSessionAudit.CanonicalRepairPlan, RetainedInspection)? {
        guard retainedRepairPlan(id: id, digest: digest) != nil,
              let record = repairPlans.first(where: { $0.plan.id == id }),
              let inspection = retainedInspection(id: record.snapshotID) else { return nil }
        return (record.plan, inspection)
    }

    /// The cache version a reader captures immediately before starting a
    /// section refresh. Present it to a conditional write when the refresh
    /// completes so the actor can reject a value from a superseded read.
    struct SectionVersion: Sendable, Equatable {
        let projectEpoch: UInt64
        let sectionRevision: UInt64
    }

    /// A cache observation is useful to a stem plan only when it names the
    /// project to which it belongs.  Track indexes repeat from zero after a
    /// project switch, so timestamps and index subsets alone cannot establish
    /// that a region inventory and a track list describe the same document.
    struct ProjectIdentity: Sendable, Equatable {
        let epoch: UInt64
        let path: String
    }

    enum MarkerPollFailure: String, Sendable, Equatable {
        case listNotOpen = "marker_list_not_open"
        case identityUnverified = "marker_list_identity_unverified"
        case rowsUnreadable = "marker_list_rows_unreadable"
        case invalidPayload = "marker_payload_decode_failed"
        case channelUnavailable = "marker_read_unavailable"
    }

    private(set) var transport = TransportState()
    private(set) var tracks: [TrackState] = []
    private(set) var channelStrips: [ChannelStripState] = []
    private(set) var regions: [RegionState] = []
    private(set) var regionsComplete = false
    private(set) var markers: [MarkerState] = []
    private(set) var markersReadable: Bool = false
    /// Whether anything has yet TRIED to read the Marker List in this process.
    ///
    /// `markersFetchedAt` advances only on a successful read, so it cannot answer this: a poll that
    /// ran and failed leaves it at `.distantPast`, exactly like a poll that never ran. A resource
    /// that wants to say why markers are unreadable needs the two told apart, or it names a cause
    /// nobody looked for.
    private(set) var markersPollAttempted: Bool = false
    private(set) var markerPollFailure: MarkerPollFailure?
    private(set) var project = ProjectInfo()
    /// The project this session last opened, or last returned to its caller. Never set by the poller,
    /// which follows whatever project is in front.
    private(set) var sessionProject: String?
    private(set) var mcuConnection = MCUConnectionState()
    private(set) var mcuDisplay = MCUDisplayState()
    /// How many times the LCD UPPER row has been written since this cache was made (#862).
    ///
    /// `MCUDisplayState` carries no timestamp, so before this nothing could tell a row Logic had
    /// just redrawn from the same bytes left over from an earlier bank. A bank move is verified
    /// by comparing this number across the press: unchanged means Logic did not redraw, whatever
    /// the row says. Lower-row writes do not count — the lower row shows values, not the window.
    private(set) var mcuUpperRowWriteSequence: UInt64 = 0
    private var projectEpoch: UInt64 = 0
    private var tracksProjectIdentity: ProjectIdentity?
    private var regionsProjectIdentity: ProjectIdentity?
    private var sectionRevisions: [CacheSectionID: UInt64] = [:]
    private var droppedStaleWriteCounts: [CacheSectionID: UInt64] = [:]
    /// #965: advances every time `axOccluded` takes a different value. The flag belongs to no
    /// section, so no section revision moves with it; this is what lets a `CaptureBoundary` see
    /// occlusion that flipped and flipped back between its two readings.
    private var occlusionRevision: UInt64 = 0

    /// Whether Logic Pro has an open document with a visible window.
    /// Defaults to true (optimistic) — StatePoller sets to false when no document detected.
    private(set) var hasDocument: Bool = true

    /// v3.1.4 (#4) — true when the StatePoller's last cycle observed AX
    /// occlusion (modal dialog or plugin floating window holding focus). In
    /// this state the cache is intentionally NOT cleared even if the AX
    /// project/track polls failed, because the failures are caused by the
    /// occluding window — not by a closed document. Resource readers that
    /// want a stale-by-occlusion signal can read this alongside
    /// `cache_age_sec` to render an accurate freshness explanation rather
    /// than silently returning prior values.
    private(set) var axOccluded: Bool = false

    /// #432 — button titles of a blocking modal dialog/sheet that owns the Logic
    /// window at the last poll, sampled from the SAME authoritative signal the
    /// transport preflight and the #431 tool audit fail closed on
    /// (`AXLogicProElements.blockingDialogInfo()`; post-classifier, so plugin
    /// editors / Smart Controls / keyboard-layout overlays are excluded). `nil`
    /// when no blocking dialog is present. Written every poll by
    /// `StatePoller.pollOnce`, exactly like `axOccluded`. The `logic://project/audit`
    /// resource — a cache-only projection that must not make live AX calls at read
    /// time — reads this via `getBlockingDialogButtons()` so it surfaces the
    /// `export_blocked_by_modal_dialog` blocker instead of a false green, matching
    /// the live tool path (#431).
    private(set) var blockingDialogButtons: [String]? = nil

    /// Timestamp of last tool call — drives adaptive poll intervals.
    private(set) var lastToolAccess: Date = .distantPast

    /// v3.1.0 (T7) — per-section "last fetched" timestamps so state resources
    /// can report an honest `cache_age_sec` / `fetched_at` to clients rather
    /// than silently serving stale data. All fields default to `.distantPast`
    /// so the envelope is `null` until the poller first writes.
    private(set) var tracksFetchedAt: Date = .distantPast
    private(set) var mixerFetchedAt: Date = .distantPast
    private(set) var projectFetchedAt: Date = .distantPast
    private(set) var markersFetchedAt: Date = .distantPast
    private(set) var regionsFetchedAt: Date = .distantPast

    /// v3.1.0 (Ralph-2 / C1 fix) — per-strip fader-echo write timestamp.
    /// Updated whenever `updateFader` ingests an MCU pitch-bend echo (or any
    /// other volume write). `MCUChannel.pollFaderEcho` compares this against
    /// its send-time stamp so a stale cache value from a previous `set_volume`
    /// cannot masquerade as a fresh echo and produce a false `verified:true`.
    private var faderUpdatedAt: [Int: Date] = [:]

    /// The master fader's last MCU echo. It has its own slot because the master is not a track:
    /// kept as strip 8 it shared a volume and a timestamp with the ninth track, so that track's
    /// echo could confirm a master write and a master echo overwrote that track's volume.
    private var masterFaderEcho: (volume: Double?, updatedAt: Date?) = (nil, nil)

    /// v3.1.3 (#1) — per-strip V-Pot LED-ring echo write timestamp. Mirrors
    /// `faderUpdatedAt` for the pan path. `MCUChannel.pollPanEcho` compares
    /// this to the send-time stamp so a previously-cached pan value cannot
    /// masquerade as a fresh Logic echo and false-positively flip a pan
    /// write to State A.
    private var panUpdatedAt: [Int: Date] = [:]

    /// v3.1.1 (P1-3) — consecutive empty-track polls observed while
    /// `hasDocument == true`. Logic Pro sporadically returns an empty track
    /// list when a modal dialog is over the arrange (file-open panel,
    /// Bounce, tempo alert, etc.) because `mainWindow` is briefly the
    /// dialog's window and the AX subtree carries no track headers. The P1-2
    /// dialog filter mitigates that, but a window-state race can still send
    /// `[]` through `updateTracks`. Without the guard the cache then reports
    /// "empty project" to clients for one poll cycle and every track tool
    /// silently degrades. We absorb the first two such polls (skip the
    /// update, keep the prior cache) and only commit `[]` once the count
    /// reaches 3 — at which point the empty state is treated as genuine
    /// (project really is empty / closed). Counter resets on any non-empty
    /// update.
    private var consecutiveEmptyPolls: Int = 0
    private static let emptyPollThreshold = 3

    // MARK: - Read access (tools call these)

    func getTransport() -> TransportState { transport }
    func getTracks() -> [TrackState] { tracks }
    func getTrack(at index: Int) -> TrackState? {
        guard tracks.indices.contains(index) else { return nil }
        return tracks[index]
    }
    func getSelectedTrack() -> TrackState? {
        tracks.first(where: { $0.isSelected })
    }
    func getChannelStrips() -> [ChannelStripState] { channelStrips }
    func getChannelStrip(at index: Int) -> ChannelStripState? {
        channelStrips.first(where: { $0.trackIndex == index })
    }
    func getRegions() -> [RegionState] { regions }
    func getRegionsComplete() -> Bool { regionsComplete }
    func getMarkers() -> [MarkerState] { markers }

    /// #1565: everything `logic://markers` reports, from one actor turn, so a commit between
    /// separate reads cannot pair old rows with a new `fetched_at` or readability.
    struct MarkerSnapshot: Sendable {
        let markers: [MarkerState]
        let fetchedAt: Date
        let readable: Bool
        let pollAttempted: Bool
        let pollFailure: MarkerPollFailure?
        let axOccluded: Bool
    }

    func markerSnapshot() -> MarkerSnapshot {
        MarkerSnapshot(
            markers: markers, fetchedAt: markersFetchedAt, readable: markersReadable,
            pollAttempted: markersPollAttempted, pollFailure: markerPollFailure, axOccluded: axOccluded
        )
    }
    func getMarkersReadable() -> Bool { markersReadable }
    func getMarkersPollAttempted() -> Bool { markersPollAttempted }
    func getMarkerPollFailure() -> MarkerPollFailure? { markerPollFailure }
    func getProject() -> ProjectInfo { project }
    func getMCUConnection() -> MCUConnectionState { mcuConnection }
    func getMCUDisplay() -> MCUDisplayState { mcuDisplay }
    func getHasDocument() -> Bool { hasDocument }
    func sectionRevision(_ section: CacheSectionID) -> UInt64 {
        sectionRevisions[section, default: 0]
    }

    /// Atomically captures the project epoch and one section's revision.
    /// Call this immediately before beginning an asynchronous refresh, then
    /// present the result to that section's `ifCurrent` write overload.
    func currentVersion(for section: CacheSectionID) -> SectionVersion {
        SectionVersion(
            projectEpoch: projectEpoch,
            sectionRevision: sectionRevisions[section, default: 0]
        )
    }

    /// #965: everything a whole-session capture must see unchanged, read in one actor hop.
    ///
    /// `axOccluded` belongs to no section, so no section version moves with it. `occlusionRevision`
    /// advances on every change of it, so occlusion that flips and flips back between two
    /// boundaries still makes them differ, where comparing the flag value alone would see them
    /// equal. `hasDocument` needs no counter: `updateDocumentState(false)` runs `clearProjectState`,
    /// which advances the project epoch every watched `SectionVersion` carries, and any flip-back
    /// of `hasDocument` must pass through false, so it moves the versions.
    /// Reading the versions one `await` at a time would also leave a gap between reads that a
    /// write can land in unseen. One synchronous call leaves neither.
    struct CaptureBoundary: Sendable, Equatable {
        let versions: [CacheSectionID: SectionVersion]
        let occlusionRevision: UInt64
        let hasDocument: Bool
        let axOccluded: Bool
    }

    func captureBoundary(watching sections: [CacheSectionID]) -> CaptureBoundary {
        var versions: [CacheSectionID: SectionVersion] = [:]
        for section in sections {
            versions[section] = currentVersion(for: section)
        }
        return CaptureBoundary(
            versions: versions,
            occlusionRevision: occlusionRevision,
            hasDocument: hasDocument,
            axOccluded: axOccluded
        )
    }

    /// Number of conditional writes rejected because their observed version
    /// no longer matches this section. This counter never decreases.
    func droppedStaleWriteCount(for section: CacheSectionID) -> UInt64 {
        droppedStaleWriteCounts[section, default: 0]
    }

    /// v3.1.4 (#4) — current AX occlusion flag. See field comment for
    /// semantics; flips to true when StatePoller detects a dialog/plugin
    /// window suppressing AX project/track reads, false on the next clean
    /// poll or when the document is genuinely closed.
    func getAXOccluded() -> Bool { axOccluded }

    /// #432 — current blocking-dialog button titles (`nil` when none). See the
    /// field comment for provenance; written every poll by `StatePoller.pollOnce`
    /// via `updateBlockingDialogButtons`, mirroring `getAXOccluded`/`updateAXOccluded`.
    func getBlockingDialogButtons() -> [String]? { blockingDialogButtons }

    /// One `auditSnapshot()` reading. Named so the session observation that both the inspection and
    /// the audit read through (`SessionPopulationObservation.observe`, #965 O3) can carry it.
    typealias AuditState = (
        hasDocument: Bool,
        axOccluded: Bool,
        projectEpoch: UInt64,
        project: ProjectInfo,
        projectFetchedAt: Date,
        transport: TransportState,
        tracks: [TrackState],
        tracksFetchedAt: Date,
        tracksProjectIdentity: ProjectIdentity?,
        regions: [RegionState],
        regionsFetchedAt: Date,
        regionsComplete: Bool,
        regionsProjectIdentity: ProjectIdentity?,
        markers: [MarkerState],
        markersFetchedAt: Date,
        channelStrips: [ChannelStripState],
        mixerFetchedAt: Date
    )

    /// Atomic, single-hop read of every field the project audit consumes.
    /// `buildAudit` previously assembled its snapshot from ~13 separate `await`
    /// calls; each was individually actor-serialized but the sequence was not a
    /// single critical section, so a concurrent poller/dispatcher write could
    /// interleave and yield a torn snapshot (e.g. `regions` from a newer track
    /// set than `tracks`). This method runs synchronously inside the actor, so
    /// all returned fields belong to one consistent cache state.
    func auditSnapshot() -> AuditState {
        (
            hasDocument: hasDocument,
            axOccluded: axOccluded,
            projectEpoch: projectEpoch,
            project: project,
            projectFetchedAt: projectFetchedAt,
            transport: transport,
            tracks: tracks,
            tracksFetchedAt: tracksFetchedAt,
            tracksProjectIdentity: tracksProjectIdentity,
            regions: regions,
            regionsFetchedAt: regionsFetchedAt,
            regionsComplete: regionsComplete,
            regionsProjectIdentity: regionsProjectIdentity,
            markers: markers,
            markersFetchedAt: markersFetchedAt,
            channelStrips: channelStrips,
            mixerFetchedAt: mixerFetchedAt
        )
    }

    /// Accept this request's native values atomically against the boundary it started with.
    /// Failed domains may preserve the ordinary cache, but never borrow its rows into this report.
    func acceptFreshPopulation(
        _ population: SessionPopulationObservation.FreshPopulation,
        ifCurrent before: CaptureBoundary,
        request: SessionPopulationObservation.Request? = nil,
        stoppingWhen stop: @Sendable () -> Bool
    ) -> SessionPopulationObservation.AcceptedPopulation? {
        // Narrowing cannot authorize writing any unrequested strip values, even if
        // a future producer accidentally supplies them with a tracks-only request.
        let sections = population.strips == nil
            ? request?.acquisitionSections ?? SessionPopulationObservation.watchedSections
            : SessionPopulationObservation.watchedSections
        guard !stop(), captureBoundary(watching: sections) == before else {
            let current = captureBoundary(watching: sections)
            let changed = sections.filter { current.versions[$0] != before.versions[$0] }.map(\.rawValue)
            Log.info("Fresh population acceptance unavailable: changed_sections=\(changed), document_changed=\(current.hasDocument != before.hasDocument), occlusion_changed=\(current.occlusionRevision != before.occlusionRevision || current.axOccluded != before.axOccluded), stable=\(population.stable)", subsystem: "poller")
            return nil
        }
        if population.stable, let info = population.project {
            updateProject(info)
            updateDocumentState(true)
            if let freshTracks = population.hasCapturedTrackExposure ? population.restoredTracks : population.tracks {
                // A completely read empty rail is positive evidence, unlike an empty failed poll.
                tracks = freshTracks
                tracksFetchedAt = population.endedAt
                tracksProjectIdentity = currentProjectIdentity()
                consecutiveEmptyPolls = 0
                advanceSectionRevision(.tracks)
            }
            if let freshStrips = population.strips { updateChannelStrips(freshStrips) }
        }
        var state = auditSnapshot()
        state.project = population.project ?? ProjectInfo()
        state.tracks = population.tracks ?? []
        state.tracksFetchedAt = population.tracks == nil ? .distantPast : population.endedAt
        state.channelStrips = population.strips ?? []
        state.mixerFetchedAt = population.strips == nil ? .distantPast : population.endedAt
        return .init(
            reading: .init(state: state, fileTrackCount: population.fileTrackCount, projectFileNotBound: false),
            boundary: captureBoundary(watching: SessionPopulationObservation.watchedSections),
            population: population
        )
    }

    // MARK: - Document state

    func updateDocumentState(_ hasDoc: Bool) {
        hasDocument = hasDoc
        if !hasDoc {
            clearProjectState()
        }
    }

    /// Apply one positive, read-only project-chooser observation as a single
    /// cache transition. Repeated positive samples must not clear the project
    /// again: `clearProjectState()` advances the project epoch and section
    /// revisions, so it is invoked only for the true-to-false document edge.
    /// Occlusion and dialog flags are always cleared because the positively
    /// identified chooser itself is the current non-document surface.
    @discardableResult
    func applyObservedProjectChooser() -> Bool {
        let documentChanged = hasDocument
        if documentChanged {
            updateDocumentState(false)
        }
        updateAXOccluded(false)
        updateBlockingDialogButtons(nil)
        return documentChanged
    }

    /// v3.1.4 (#4) — set the AX occlusion flag. Idempotent; called every
    /// poll cycle by `StatePoller.pollOnce`.
    func updateAXOccluded(_ occluded: Bool) {
        if axOccluded != occluded {
            occlusionRevision += 1
        }
        axOccluded = occluded
    }

    /// #432 — set the cached blocking-dialog signal (button titles, or `nil`
    /// when no blocking dialog owns the Logic window). Idempotent; called every
    /// poll cycle by `StatePoller.pollOnce` from
    /// `AXLogicProElements.blockingDialogInfo()`, mirroring `updateAXOccluded`.
    func updateBlockingDialogButtons(_ buttons: [String]?) {
        blockingDialogButtons = buttons
    }

    func setSessionProject(_ path: String?) { sessionProject = path }

    func clearProjectState() {
        project = ProjectInfo()
        advanceProjectEpoch()
        clearProjectDependentState()
        advanceSectionRevision(.project)
    }

    /// A validated project path is the cross-section discriminator for cache
    /// observations.  Keep this deliberately strict: an empty or relative
    /// value is not an identity a stem plan may use.
    func currentProjectIdentity() -> ProjectIdentity? {
        guard let path = Self.canonicalProjectPath(project.filePath) else { return nil }
        return ProjectIdentity(epoch: projectEpoch, path: path)
    }

    private static func canonicalProjectPath(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("/") else {
            return nil
        }
        return URL(fileURLWithPath: raw).standardizedFileURL.path
    }

    private func clearProjectDependentState() {
        tracks = []
        channelStrips = []
        regions = []
        regionsComplete = false
        tracksProjectIdentity = nil
        regionsProjectIdentity = nil
        markers = []
        markersReadable = false
        markersPollAttempted = false
        markerPollFailure = nil
        // Re-initialising transport picks up its default `lastUpdated =
        // .distantPast`, which is how snapshot() signals "stale" to readers
        // (transport_age_sec becomes astronomically large). Clients can
        // combine hasDocument with transport_age_sec to distinguish
        // "no project open" from "project open, idle playback".
        transport = TransportState()
        tracksFetchedAt = .distantPast
        mixerFetchedAt = .distantPast
        regionsFetchedAt = .distantPast
        markersFetchedAt = .distantPast
        advanceSectionRevision(.transport)
        advanceSectionRevision(.tracks)
        advanceSectionRevision(.mixer)
    }

    /// After a single-step mutation has written, every track, mixer and transport observation
    /// taken before it is history, not the current state. The rows stay (their identities still
    /// resolve targets) but stop counting as live until a fresh poll commits, and the revisions
    /// advance so a poll that started before the write cannot commit over them.
    func invalidateMutatedObservations() {
        tracksFetchedAt = .distantPast
        mixerFetchedAt = .distantPast
        transport.lastUpdated = .distantPast
        advanceSectionRevision(.transport)
        advanceSectionRevision(.tracks)
        advanceSectionRevision(.mixer)
    }

    // MARK: - Write access (poller calls these)

    private func ensureTrackExists(at index: Int) {
        guard index >= 0 else { return }
        while tracks.count <= index {
            let nextIndex = tracks.count
            tracks.append(
                TrackState(
                    id: nextIndex,
                    name: "Track \(nextIndex + 1)",
                    type: .unknown,
                    liveIdentityBacked: false
                )
            )
        }
    }

    private func ensureChannelStripExists(at index: Int) {
        guard index >= 0 else { return }
        while channelStrips.count <= index {
            channelStrips.append(ChannelStripState(trackIndex: channelStrips.count))
        }
    }

    private func advanceSectionRevision(_ section: CacheSectionID) {
        sectionRevisions[section, default: 0] += 1
    }

    /// Advances the cache's project epoch without changing section content.
    /// Project lifecycle invalidation normally reaches this through
    /// `clearProjectState`; the standalone operation is useful when an
    /// authoritative project identity change has already been applied by a
    /// different cache owner.
    func advanceProjectEpoch() {
        projectEpoch += 1
    }

    /// Returns whether a refresh that began at `observed` can still write the
    /// given section. A rejected refresh changes no section state; only the
    /// per-section diagnostic counter records the drop.
    private func accepts(
        _ observed: SectionVersion,
        for section: CacheSectionID
    ) -> Bool {
        guard projectEpoch == observed.projectEpoch,
              sectionRevisions[section, default: 0] == observed.sectionRevision else {
            droppedStaleWriteCounts[section, default: 0] += 1
            Log.debug(
                "stale write refused for \(section.rawValue): observed "
                + "(epoch \(observed.projectEpoch), rev \(observed.sectionRevision)) vs current "
                + "(epoch \(projectEpoch), rev \(sectionRevisions[section, default: 0]))",
                subsystem: "cache"
            )
            return false
        }
        return true
    }

    func updateTransport(_ state: TransportState) {
        transport = state
        advanceSectionRevision(.transport)
    }

    /// Applies `state` only if the transport has not changed since `observed`
    /// was captured before the read that produced it.
    @discardableResult
    func updateTransport(_ state: TransportState, ifCurrent observed: SectionVersion) -> Bool {
        guard accepts(observed, for: .transport) else { return false }
        updateTransport(state)
        return true
    }

    func updateTracks(_ newTracks: [TrackState]) {
        // v3.1.1 (P1-3) — debounce empty-list overwrites caused by a modal
        // dialog briefly occluding the arrange window. While `hasDocument`
        // is true and the prior cache was non-empty, the first two empty
        // polls are absorbed (cache preserved, fetchedAt left untouched so
        // `cache_age_sec` keeps growing — clients can still see staleness).
        // After `emptyPollThreshold` consecutive empties we commit `[]` so
        // a genuinely closed/empty project is eventually reflected.
        if newTracks.isEmpty && hasDocument && !tracks.isEmpty {
            consecutiveEmptyPolls += 1
            if consecutiveEmptyPolls < Self.emptyPollThreshold {
                return
            }
            // Threshold reached — let the empty update through and reset so
            // we don't permanently suppress the next empty/non-empty cycle.
            consecutiveEmptyPolls = 0
        } else if !newTracks.isEmpty {
            consecutiveEmptyPolls = 0
        }
        tracks = newTracks
        tracksFetchedAt = Date()
        tracksProjectIdentity = currentProjectIdentity()
        advanceSectionRevision(.tracks)
    }

    /// Applies `newTracks` only if the tracks section has not moved on since
    /// `observed` was captured before the read that produced it.
    @discardableResult
    func updateTracks(_ newTracks: [TrackState], ifCurrent observed: SectionVersion) -> Bool {
        guard accepts(observed, for: .tracks) else { return false }
        updateTracks(newTracks)
        return true
    }

    /// #668 — the write outcome a refresh RECEIPT needs, computed without a gap.
    ///
    /// `updateTracks(_:ifCurrent:)` answers "the compare-and-swap accepted", which is a different
    /// question: the occlusion debounce above accepts and then returns without touching tracks,
    /// timestamp, or revision, so `refresh_cache` reported `refreshed: true` for a poll that wrote
    /// nothing. Computing the difference in the poller does not fix it — that needs a second actor
    /// call to read the revision, and any other writer to this section (MCU feedback, a track
    /// dispatcher, the server's own load path) can advance it in that window and be credited to
    /// the poll. This is the only place it can be answered atomically, because nothing can
    /// interleave inside one synchronous actor method.
    ///
    /// Tracks is the only section that needs this: project, transport and mixer have no path that
    /// accepts and then declines to write.
    @discardableResult
    func applyTracks(_ newTracks: [TrackState], ifCurrent observed: SectionVersion) -> Bool {
        guard accepts(observed, for: .tracks) else { return false }
        let before = sectionRevisions[.tracks, default: 0]
        updateTracks(newTracks)
        return sectionRevisions[.tracks, default: 0] != before
    }

    /// #1565 (review of #1672): a readable track observation from a poll cycle, committed in ONE
    /// actor turn with what that observation proves — a document is open and nothing occludes the
    /// arrange area. Separate calls let a reader, or a passive waiter whose wait expired, take
    /// a snapshot with the new rows and `fetched_at` but the previous cycle's `ax_occluded`.
    /// Returns what `applyTracks` returns; on a refused compare-and-swap nothing is written.
    func applyTrackObservation(_ newTracks: [TrackState], ifCurrent observed: SectionVersion) -> Bool {
        guard accepts(observed, for: .tracks) else { return false }
        updateDocumentState(true)
        updateAXOccluded(false)
        let before = sectionRevisions[.tracks, default: 0]
        updateTracks(newTracks)
        return sectionRevisions[.tracks, default: 0] != before
    }

    /// v3.1.1 (P1-3) — exposed for diagnostics and tests. Returns the number
    /// of consecutive empty `updateTracks([])` calls suppressed since the
    /// last non-empty update. Resets to 0 once any non-empty update lands or
    /// once an empty update finally commits at the threshold.
    func getConsecutiveEmptyPolls() -> Int { consecutiveEmptyPolls }

    func getTracksFetchedAt() -> Date { tracksFetchedAt }
    func getMixerFetchedAt() -> Date { mixerFetchedAt }
    func getProjectFetchedAt() -> Date { projectFetchedAt }
    func getMarkersFetchedAt() -> Date { markersFetchedAt }
    func getRegionsFetchedAt() -> Date { regionsFetchedAt }

    func updateTrack(at index: Int, mutator: (inout TrackState) -> Void) {
        ensureTrackExists(at: index)
        guard tracks.indices.contains(index) else { return }
        mutator(&tracks[index])
        advanceSectionRevision(.tracks)
    }

    /// Applies the track mutation only if the tracks section has not moved on
    /// since `observed` was captured before the read that produced it.
    @discardableResult
    func updateTrack(
        at index: Int,
        ifCurrent observed: SectionVersion,
        mutator: (inout TrackState) -> Void
    ) -> Bool {
        guard accepts(observed, for: .tracks) else { return false }
        updateTrack(at: index, mutator: mutator)
        return true
    }

    /// Mark exactly one track as selected, clearing the flag on every other
    /// track. Mirrors Logic Pro's single-selection model so the cache never
    /// reports two tracks selected at once.
    func selectOnly(trackAt index: Int) {
        ensureTrackExists(at: index)
        guard tracks.indices.contains(index) else { return }
        for i in tracks.indices {
            tracks[i].isSelected = (i == index)
            tracks[i].selectionReadback = nil
        }
        advanceSectionRevision(.tracks)
    }

    /// Applies the selection only if the tracks section has not moved on since
    /// `observed` was captured before the read that produced it.
    @discardableResult
    func selectOnly(trackAt index: Int, ifCurrent observed: SectionVersion) -> Bool {
        guard accepts(observed, for: .tracks) else { return false }
        selectOnly(trackAt: index)
        return true
    }

    func updateChannelStrips(_ strips: [ChannelStripState]) {
        channelStrips = strips
        mixerFetchedAt = Date()
        advanceSectionRevision(.mixer)
    }

    /// Applies `strips` only if the mixer has not changed since `observed` was
    /// captured before the read that produced it.
    @discardableResult
    func updateChannelStrips(
        _ strips: [ChannelStripState],
        ifCurrent observed: SectionVersion
    ) -> Bool {
        guard accepts(observed, for: .mixer) else { return false }
        updateChannelStrips(strips)
        return true
    }

    func updateRegions(_ newRegions: [RegionState], complete: Bool) {
        regions = newRegions
        regionsComplete = complete
        regionsFetchedAt = Date()
        regionsProjectIdentity = currentProjectIdentity()
    }

    /// Applies a region inventory only when the project identity observed
    /// before the asynchronous region read is still current.  A project switch
    /// while that read is in flight must not attach the old document's regions
    /// to the new document.
    @discardableResult
    func updateRegions(
        _ newRegions: [RegionState],
        complete: Bool,
        ifCurrent observed: ProjectIdentity?
    ) -> Bool {
        guard currentProjectIdentity() == observed else {
            return false
        }
        regions = newRegions
        regionsComplete = complete
        regionsFetchedAt = Date()
        regionsProjectIdentity = observed
        return true
    }

    func updateMarkers(_ newMarkers: [MarkerState]) {
        // v3.1.9 (Issue #8) — always advance `markersFetchedAt`, even when
        // the list is unchanged. Previously the equality short-circuit
        // skipped the timestamp update, so a poller that successfully
        // observed "still no markers" twice in a row left
        // `markersFetchedAt == .distantPast` — and the resource handler
        // reported `source: "default"` instead of `"ax_live"`, making
        // "honest empty" indistinguishable from "never polled". The data
        // assignment is still guarded so listeners that diff
        // `cache.markers` directly don't see redundant publishes.
        markersFetchedAt = Date()
        markersReadable = true
        markersPollAttempted = true
        markerPollFailure = nil
        if markers != newMarkers {
            markers = newMarkers
        }
    }

    func markMarkersUnreadable(_ failure: MarkerPollFailure = .channelUnavailable) {
        markersReadable = false
        markersPollAttempted = true
        markerPollFailure = failure
    }

    func updateProject(_ info: ProjectInfo) {
        let previousIdentity = currentProjectIdentity()
        let incomingIdentity = Self.canonicalProjectPath(info.filePath)
        // A positive identity change (including losing a previously known
        // identity) invalidates every project-scoped observation.  This is the
        // boundary that prevents a fresh new-project track list from borrowing
        // a recent region inventory whose track indexes happened to overlap.
        if previousIdentity?.path != incomingIdentity,
           previousIdentity != nil || incomingIdentity != nil {
            advanceProjectEpoch()
            clearProjectDependentState()
        }
        project = info
        projectFetchedAt = Date()
        advanceSectionRevision(.project)
    }

    /// Applies `info` only if the project section has not changed since
    /// `observed` was captured before the read that produced it.
    @discardableResult
    func updateProject(_ info: ProjectInfo, ifCurrent observed: SectionVersion) -> Bool {
        guard accepts(observed, for: .project) else { return false }
        updateProject(info)
        return true
    }

    // MARK: - MCU Feedback Write

    func updateFader(strip: Int, volume: Double) {
        ensureChannelStripExists(at: strip)
        guard channelStrips.indices.contains(strip) else { return }
        channelStrips[strip].volume = volume
        // v3.1.0 (Ralph-2 / C1) — stamp the write time so pollFaderEcho can
        // tell a fresh echo from a stale cache hit left over from a prior
        // identical-value set_volume call.
        faderUpdatedAt[strip] = Date()
        advanceSectionRevision(.mixer)
    }

    /// Applies the fader value only if the mixer has not changed since
    /// `observed` was captured before the read that produced it.
    @discardableResult
    func updateFader(
        strip: Int,
        volume: Double,
        ifCurrent observed: SectionVersion
    ) -> Bool {
        guard accepts(observed, for: .mixer) else { return false }
        updateFader(strip: strip, volume: volume)
        return true
    }

    /// v3.1.0 (Ralph-2 / C1) — last time an MCU echo (or any other caller)
    /// wrote a volume into this strip. Returns nil when no write has been
    /// observed on this strip this session.
    func getFaderUpdatedAt(strip: Int) -> Date? {
        faderUpdatedAt[strip]
    }

    /// v3.1.3 (#1) — write a pan value (-1.0..+1.0) for the given strip and
    /// stamp the moment the echo arrived. Decoded from MCU V-Pot LED-ring
    /// CC 0x30..0x37 frames by `MCUFeedbackParser`.
    func updatePan(strip: Int, value: Double) {
        ensureChannelStripExists(at: strip)
        guard channelStrips.indices.contains(strip) else { return }
        channelStrips[strip].pan = min(max(value, -1.0), 1.0)
        panUpdatedAt[strip] = Date()
        advanceSectionRevision(.mixer)
    }

    /// Applies the pan value only if the mixer has not changed since
    /// `observed` was captured before the read that produced it.
    @discardableResult
    func updatePan(
        strip: Int,
        value: Double,
        ifCurrent observed: SectionVersion
    ) -> Bool {
        guard accepts(observed, for: .mixer) else { return false }
        updatePan(strip: strip, value: value)
        return true
    }

    /// v3.1.3 (#1) — last time a V-Pot LED-ring echo wrote a pan into this
    /// strip. Returns nil when no echo has been observed this session.
    func getPanUpdatedAt(strip: Int) -> Date? {
        panUpdatedAt[strip]
    }

    /// v3.1.3 (#1) — current cached pan for the strip, or nil when the
    /// strip hasn't been initialised. Convenience for `pollPanEcho`.
    func getPanValue(strip: Int) -> Double? {
        guard let cs = getChannelStrip(at: strip) else { return nil }
        return cs.pan
    }

    /// v3.4.5-rc5 — TOCTOU race fix. Atomic snapshot
    /// of (volume, faderUpdatedAt) for a strip in a single actor turn.
    ///
    /// Background: `pollFaderEcho` previously read the volume and the
    /// timestamp in two separate `await cache.…` calls. Between those
    /// awaits a concurrent MCU feedback event could land via
    /// `updateFader`, pairing an old value from the first read with a new
    /// timestamp from the second — and a stale value could then pass the
    /// `writtenAt > sendAt` freshness guard and false-positive State A on
    /// a disconnected transport. Reading both in one actor turn closes the
    /// window. Returns `(nil, nil)` when the strip has no cached state.
    func getFaderEchoSnapshot(strip: Int) -> (volume: Double?, updatedAt: Date?) {
        return (channelStrips.indices.contains(strip) ? channelStrips[strip].volume : nil,
                faderUpdatedAt[strip])
    }

    func updateMasterFader(volume: Double) {
        masterFaderEcho = (volume, Date())
    }

    /// Master counterpart to `getFaderEchoSnapshot(strip:)`, read in the same single actor turn.
    func getMasterFaderEchoSnapshot() -> (volume: Double?, updatedAt: Date?) {
        masterFaderEcho
    }

    /// v3.4.5-rc5. Pan counterpart to
    /// `getFaderEchoSnapshot`. Same atomicity rationale.
    func getPanEchoSnapshot(strip: Int) -> (pan: Double?, updatedAt: Date?) {
        return (channelStrips.indices.contains(strip) ? channelStrips[strip].pan : nil,
                panUpdatedAt[strip])
    }

    func updateMCUConnection(_ state: MCUConnectionState) {
        var previous = mcuConnection
        // LCD/keepalive feedback updates liveness, not the physical Mixer observation.
        // Connection, registration and endpoint identity changes still invalidate it.
        previous.lastFeedbackAt = state.lastFeedbackAt
        mcuConnection = state
        if previous != state { advanceSectionRevision(.mixer) }
    }

    /// Applies the connection state only if the mixer has not changed since
    /// `observed` was captured before the read that produced it.
    /// The material version is not a heartbeat certificate: retain newer
    /// liveness received during the read of the same connection state.
    /// Material transitions and atomic mutations can intentionally clear it.
    @discardableResult
    func updateMCUConnection(
        _ state: MCUConnectionState,
        ifCurrent observed: SectionVersion
    ) -> Bool {
        guard accepts(observed, for: .mixer) else { return false }
        var replacement = state
        var current = mcuConnection
        current.lastFeedbackAt = replacement.lastFeedbackAt
        if current == replacement, let latest = mcuConnection.lastFeedbackAt,
           replacement.lastFeedbackAt.map({ $0 < latest }) ?? true {
            replacement.lastFeedbackAt = latest
        }
        updateMCUConnection(replacement)
        return true
    }

    /// v3.8.0 (WS6 / AC3, audit #7) — atomic read-modify-write of the MCU
    /// connection state within a single actor turn. The MCU feedback parser
    /// and the channel's start()/stop() both touch this struct; a
    /// get→mutate→set split across `await` boundaries let a concurrent writer
    /// lose an update (e.g. a feedback event flipping `isConnected` between a
    /// stop()'s read and its write). Mutating in place on the actor closes
    /// that window structurally.
    func updateMCUConnection(mutator: (inout MCUConnectionState) -> Void) {
        var previous = mcuConnection
        mutator(&mcuConnection)
        previous.lastFeedbackAt = mcuConnection.lastFeedbackAt
        if previous != mcuConnection { advanceSectionRevision(.mixer) }
    }

    /// Applies the connection mutation only if the mixer has not changed
    /// since `observed` was captured before the read that produced it.
    @discardableResult
    func updateMCUConnection(
        ifCurrent observed: SectionVersion,
        mutator: (inout MCUConnectionState) -> Void
    ) -> Bool {
        guard accepts(observed, for: .mixer) else { return false }
        updateMCUConnection(mutator: mutator)
        return true
    }

    func updateMCUDisplay(_ display: MCUDisplayState) {
        mcuDisplay = display
        // A whole-display replacement rewrites the upper row too.
        mcuUpperRowWriteSequence &+= 1
    }

    /// The upper row and its write count in ONE actor turn (#862). Two reads across an `await`
    /// could pair a row from before a redraw with a count from after it — the same TOCTOU that
    /// `getFaderEchoSnapshot` closes for faders.
    func mcuUpperRowSnapshot() -> (row: String, sequence: UInt64) {
        (mcuDisplay.upperRow, mcuUpperRowWriteSequence)
    }

    func updateMCUDisplayRow(upper: Bool, text: String, offset: Int) {
        if upper {
            var row = Array(mcuDisplay.upperRow)
            for (i, ch) in text.enumerated() {
                let pos = offset + i
                if pos < row.count { row[pos] = ch }
            }
            mcuDisplay.upperRow = String(row)
            // Counted even when the bytes did not change: a redraw with identical names is
            // still a redraw, and the caller decides what an unchanged row means.
            mcuUpperRowWriteSequence &+= 1
        } else {
            var row = Array(mcuDisplay.lowerRow)
            for (i, ch) in text.enumerated() {
                let pos = (offset - 0x38) + i
                if pos >= 0 && pos < row.count { row[pos] = ch }
            }
            mcuDisplay.lowerRow = String(row)
        }
    }

    // MARK: - Tool access tracking

    func recordToolAccess() {
        lastToolAccess = Date()
    }

    func timeSinceLastToolAccess() -> TimeInterval {
        Date().timeIntervalSince(lastToolAccess)
    }

    // MARK: - Bulk state for diagnostics

    struct CacheSnapshot: Sendable {
        /// nil when transport was never fetched: an age from `.distantPast` is seconds since
        /// year 1 (#1565: 3.20.1 reported 63931819894.4).
        let transportAge: TimeInterval?
        let trackCount: Int
        let regionCount: Int
        let markerCount: Int
        let projectName: String
        let pollMode: String
    }

    func snapshot() -> CacheSnapshot {
        let idle = timeSinceLastToolAccess()
        let mode = idle < 5 ? "active" : "idle"
        return CacheSnapshot(
            transportAge: transport.lastUpdated > .distantPast
                ? max(0, Date().timeIntervalSince(transport.lastUpdated)) : nil,
            trackCount: tracks.count,
            regionCount: regions.count,
            markerCount: markers.count,
            projectName: project.name,
            pollMode: mode
        )
    }
}
