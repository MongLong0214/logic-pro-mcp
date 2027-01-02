import Foundation

/// Thread-safe in-memory cache for Logic Pro project state.
/// Read by tools for instant response; written by the StatePoller.
actor StateCache {
    /// Retained reports are historical observations, not current-state assertions. They do not
    /// refresh on lookup and cannot be looked up in a different cache or project epoch.
    static let sessionCaptureLimit = 8
    static let sessionCaptureByteLimit = 2 * 1024 * 1024
    static let sessionCaptureLifetimeSeconds = 600
    static let sessionCaptureLifetime: Duration = .seconds(sessionCaptureLifetimeSeconds)
    private struct RetainedSessionReport: Sendable {
        let id: String
        let json: String
        let colors: [(String, SavedTrackColor.Reading)]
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
    // Retain only recent removal causes, never discarded captures or their contents.
    private var removedReportIDs: [(id: String, reason: String)] = []

    private func rememberRemoval(_ id: String, _ reason: String) {
        if removedReportIDs.count == Self.sessionCaptureLimit * 4 { removedReportIDs.removeFirst() }
        removedReportIDs.append((id, reason))
    }

    private func pruneReports(at now: ContinuousClock.Instant, checkDocument: Bool = true) {
        var retained: [RetainedSessionReport] = []
        for report in sessionReports {
            if report.expiresAt <= now { rememberRemoval(report.id, "expired") }
            else if report.projectEpoch != projectEpoch ||
                (checkDocument && (report.projectPath != project.filePath || report.hasDocument != hasDocument)) {
                rememberRemoval(report.id, "no_longer_current")
            } else { retained.append(report) }
        }
        sessionReports = retained
    }

    func organizeSnapshotFailure(_ id: String) -> String {
        pruneReports(at: sessionCaptureNow())
        guard Self.sessionReportHasBoundPath(project.filePath) else { return "unbound" }
        if let report = sessionReports.first(where: { $0.id == id }) {
            return report.capture == nil || report.request == nil ? "unbound" : "no_longer_current"
        }
        return removedReportIDs.last(where: { $0.id == id })?.reason ?? "unknown"
    }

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
        storeSessionReport(id: id, json: json, capturedEpoch: capturedEpoch, capturedPath: capturedPath,
                           capture: capture, request: request, stoppingWhen: stop) == .retained
    }

    enum ReportStorage: String, Sendable {
        case retained, cancelled, ownershipLost, unboundPath, reportTooLarge, epochChanged, pathChanged
        case captureIDMismatch, captureEpochMismatch, capturePathMismatch, contentEncodingFailed, combinedSizeExceeded
    }

    func savedColorBinding(_ ref: String, snapshotID: String? = nil) -> SavedTrackColor.Reading? {
        let now = sessionCaptureNow()
        for report in sessionReports.reversed() where report.expiresAt > now && report.projectEpoch == projectEpoch
            && report.projectPath == project.filePath && report.hasDocument == hasDocument {
            if let snapshotID, report.id != snapshotID { continue }
            let matches = report.colors.filter { $0.0 == ref }
            if !matches.isEmpty { return matches.count == 1 ? matches[0].1 : nil }
        }
        return nil
    }

    func storeSessionReport(id: String, json: String, capturedEpoch: UInt64, capturedPath: String?,
                            capture: SessionPopulationObservation.Capture? = nil,
                            request: SessionPopulationObservation.Request? = nil,
                            colors: [(String, SavedTrackColor.Reading)] = [],
                            stoppingWhen stop: @Sendable () -> Bool = { false }) -> ReportStorage {
        guard !Task.isCancelled else { return .cancelled }
        guard !stop() else { return .ownershipLost }
        let now = sessionCaptureNow()
        pruneReports(at: now, checkDocument: false)
        guard Self.sessionReportHasBoundPath(capturedPath) else { return .unboundPath }
        let reportBytes = json.utf8.count
        guard reportBytes <= Self.sessionCaptureByteLimit else { return .reportTooLarge }
        guard capturedEpoch == projectEpoch else { return .epochChanged }
        guard capturedPath == project.filePath else { return .pathChanged }
        // Encoding only measures bounded storage. Keep the original native provenance.
        if let capture {
            guard capture.captureID == id else { return .captureIDMismatch }
            guard capture.projectEpoch == capturedEpoch else { return .captureEpochMismatch }
            guard capture.project.filePath == capturedPath else { return .capturePathMismatch }
            guard let data = try? JSONEncoder().encode(InspectionContent(
                project: capture.project, tracks: capture.tracks, strips: capture.channelStrips)) else {
                return .contentEncodingFailed
            }
            guard data.count + reportBytes <= Self.sessionCaptureByteLimit else { return .combinedSizeExceeded }
        }
        guard !Task.isCancelled else { return .cancelled }
        guard !stop() else { return .ownershipLost }
        if sessionReports.count == Self.sessionCaptureLimit {
            let evicted = sessionReports.removeFirst()
            rememberRemoval(evicted.id, "evicted")
        }
        sessionReports.append(RetainedSessionReport(
            id: id, json: json, colors: colors, projectEpoch: capturedEpoch, projectPath: capturedPath,
            hasDocument: hasDocument, capture: capture, request: request,
            expiresAt: now.advanced(by: Self.sessionCaptureLifetime)
        ))
        return .retained
    }

    func retainedSessionReport(id: String) -> String? {
        let now = sessionCaptureNow()
        pruneReports(at: now)
        return sessionReports.first { $0.id == id }?.json
    }

    func remainingSeconds(_ inspection: RetainedInspection) -> Int {
        max(0, Int(sessionCaptureNow().duration(to: inspection.expiresAt).components.seconds))
    }

    func retainedInspection(id: String) -> RetainedInspection? {
        guard retainedSessionReport(id: id) != nil,
              let report = sessionReports.first(where: { $0.id == id }),
              let capture = report.capture, let request = report.request else { return nil }
        return RetainedInspection(capture: capture, request: request, expiresAt: report.expiresAt)
    }

    /// Recover a unique held or restored pair for this exact issued physical
    /// source. This is a historical tether, never current membership or write
    /// permission; the scalar operation must independently renew both ends.
    func retainedMixerAssociation(reference: TargetReference, source: AXMixerStripBinding.Binding,
                                  snapshot: TargetRegistrySnapshot) -> AccessibilityChannel.HeldSelectionAssociation.Pair? {
        let now = sessionCaptureNow()
        pruneReports(at: now)
        var result: AccessibilityChannel.HeldSelectionAssociation.Pair?
        for report in sessionReports {
            guard let capture = report.capture, capture.targetSnapshot == snapshot,
                  capture.before == capture.after, capture.referencesEnabled, !capture.referencesStale,
                  let population = capture.freshPopulation, population.stable,
                  population.namingSelectionPreserved else { continue }
            let rows = capture.channelStrips.indices.filter {
                capture.mixerReference(at: $0) == reference && capture.channelStrips[$0].physicalBinding?.matches(source) == true
            }
            guard rows.count == 1 else { continue }
            let pairs = population.selectionAssociations.filter { $0.strip.matches(source) }
            // Reading the routing makes Logic draw strips anew and leaves few pairs in that capture (#291, 5 of 31):
            // a report without a pair for this strip says nothing about it.
            if pairs.isEmpty { continue }
            guard pairs.count == 1, let pair = pairs.first,
                  population.selectionAssociations.filter({ $0.track.matches(pair.track) }).count == 1 else { return nil }
            if let result, !result.track.matches(pair.track) { return nil }
            result = pair
        }
        return result
    }

    /// An Arrange reference cannot address a Mixer ordinal. Retain only the
    /// actual issued header's unique physical pair; the writer
    /// still revalidates current CF membership before every action.
    func retainedTrackMixerAssociation(reference: TargetReference, track: AXTrackBinding.Binding,
                                       snapshot: TargetRegistrySnapshot) -> AccessibilityChannel.HeldSelectionAssociation.Pair? {
        let now = sessionCaptureNow()
        pruneReports(at: now)
        var result: AccessibilityChannel.HeldSelectionAssociation.Pair?
        for report in sessionReports {
            guard let capture = report.capture, capture.targetSnapshot == snapshot,
                  capture.before == capture.after, capture.referencesEnabled, !capture.referencesStale,
                  let issued = capture.issued, let population = capture.freshPopulation, population.stable,
                  population.namingSelectionPreserved else { continue }
            let tracks = TrackReferenceIssuance.liveInventory(capture.tracks)
            let rows = tracks.indices.filter {
                $0 < issued.byRow.count && issued.byRow[$0] == reference && tracks[$0].physicalBinding?.matches(track) == true
            }
            guard rows.count == 1 else { continue }
            let pairs = population.selectionAssociations.filter { $0.track.matches(track) }
            if pairs.isEmpty { continue }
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
        let now = captureBoundary(watching: SessionPopulationObservation.watchedSections)
        let prior = capture.after
        guard SessionPopulationObservation.captureMovementReason(capture: capture) == nil,
              now.hasDocument == prior.hasDocument, now.axOccluded == prior.axOccluded,
              now.occlusionRevision == prior.occlusionRevision else { return false }
        var current = true
        // Report every section that moved; the first one must not hide the next.
        for section in SessionPopulationObservation.watchedSections where now.versions[section] != prior.versions[section] {
            guard let start = prior.versions[section], start.projectEpoch == now.versions[section]?.projectEpoch,
                  start.sectionRevision >= lastContentChange[section, default: 0],
                  section != .tracks || start.sectionRevision >= lastTrackSelectionChange
                      || Self.sameSelection(capture.tracks, tracks) else {
                if section == .tracks {
                    let delta = Self.trackDifference(capture.tracks, tracks)
                    Log.info("Inspection changed section=tracks writer=\(trackRevisionWriter) content_revision=\(lastTrackContentChange) selection_revision=\(lastTrackSelectionChange) delta=\(delta)", subsystem: "poller")
                } else if section == .mixer {
                    Log.info("Inspection changed section=mixer delta=\(Self.stripDifference(capture.channelStrips, channelStrips))", subsystem: "poller")
                } else {
                    Log.info("Inspection changed section=\(section.rawValue)", subsystem: "poller")
                }
                current = false
                continue
            }
        }
        return current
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

    struct PopulationConflict: Error {
        let sections: [String]
    }

    func acceptOwnedPopulation(_ population: SessionPopulationObservation.FreshPopulation,
        started: CaptureBoundary, request: SessionPopulationObservation.Request,
        stoppingWhen stop: @Sendable () -> Bool) throws -> SessionPopulationObservation.AcceptedPopulation {
        let boundary = population.associationReadbackBoundary ?? started
        // An independent read after restoring selection can renew the selection
        // boundary, but cannot erase a concurrent edit from the original walk.
        if let tracks = started.versions[.tracks], tracks.sectionRevision < lastTrackContentChange {
            Log.info("Inspection refused: tracks changed during the reading, writer=\(trackContentWriter)", subsystem: "poller")
            throw PopulationConflict(sections: ["tracks"])
        }
        if let accepted = acceptFreshPopulation(population, ifCurrent: boundary, request: request, stoppingWhen: stop) {
            return accepted
        }
        try SessionPopulationObservation.requireOwnedAcquisition()
        let current = captureBoundary(watching: request.acquisitionSections)
        let changed = request.acquisitionSections.filter { current.versions[$0] != boundary.versions[$0] }
        guard !changed.isEmpty else { throw SessionPopulationObservation.AcquisitionError.ownershipLost }
        throw PopulationConflict(sections: changed.map(\.rawValue))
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
        let current = captureBoundary(watching: sections)
        var expected = before.versions
        if let start = expected[.tracks], let end = current.versions[.tracks],
           start.projectEpoch == end.projectEpoch, start.sectionRevision >= lastTrackContentChange,
           start.sectionRevision >= lastTrackSelectionChange
               || Self.sameSelection(population.hasCapturedTrackExposure ? population.restoredTracks : population.tracks, tracks)
               || (request?.allowUINavigation == true
               && population.uiEffects.navigationPerformed
               && population.uiEffects.attempted.contains(where: { ["track_selection", "mixer_selection"].contains($0) })) {
            expected[.tracks] = end
        }
        guard !stop(), current.versions == expected, current.hasDocument == before.hasDocument,
              current.occlusionRevision == before.occlusionRevision, current.axOccluded == before.axOccluded else {
            let changed = sections.filter { current.versions[$0] != before.versions[$0] }.map(\.rawValue)
            Log.info("Fresh population acceptance unavailable: changed_sections=\(changed), document_changed=\(current.hasDocument != before.hasDocument), occlusion_changed=\(current.occlusionRevision != before.occlusionRevision || current.axOccluded != before.axOccluded), stable=\(population.stable)", subsystem: "poller")
            return nil
        }
        if population.stable, let info = population.project {
            updateProject(info)
            updateDocumentState(true)
            if let freshTracks = population.hasCapturedTrackExposure ? population.restoredTracks : population.tracks {
                // A completely read empty rail is positive evidence, unlike an empty failed poll.
                tracks = freshTracks.map { keepingPolledType($0) }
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
        lastRail = nil
        railIdentityUncertain = false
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
                    selectionUnread: true,
                    liveIdentityBacked: false
                )
            )
        }
    }

    // Ordinary CAS and retained captures still see every revision. A fresh AX
    // walk can outlive equal polls and its own MCU Select echoes, never an edit
    // (including a rename followed by a rename back).
    // CAS still advances on an equal poll. Retained plans care about intervening
    // content changes, including a change followed by a return to the same value.
    private var lastContentChange: [CacheSectionID: UInt64] = [:]
    private var lastTrackContentChange: UInt64 { lastContentChange[.tracks, default: 0] }
    private var lastTrackSelectionChange: UInt64 = 0

    /// The surface repeats a selection when Logic gets round to it, seconds after a command put it back.
    /// An echo that names what the reading itself saw is no change of the session.
    private static func sameSelection(_ read: [TrackState]?, _ cached: [TrackState]) -> Bool {
        guard let read else { return false }
        return read.map(\.isSelected) == cached.map(\.isSelected)
    }

    private static func sameTrackContent(_ a: TrackState, _ b: TrackState) -> Bool {
        guard a.id == b.id, a.name.utf8.elementsEqual(b.name.utf8), a.type == b.type,
              a.isMuted == b.isMuted, a.isSoloed == b.isSoloed, a.isArmed == b.isArmed,
              a.isInputMonitoring == b.isInputMonitoring, a.hideButtonReadback == b.hideButtonReadback,
              a.levelDB == b.levelDB, a.pan == b.pan, a.panObserved == b.panObserved,
              a.automationMode == b.automationMode, a.color == b.color, a.placeholder == b.placeholder,
              a.liveIdentityBacked == b.liveIdentityBacked, a.isStackHeader == b.isStackHeader,
              a.stackCollapsed == b.stackCollapsed else { return false }
        switch (a.physicalBinding, b.physicalBinding) {
        case (nil, nil): return true
        case (.some(let lhs), .some(let rhs)): return lhs.matches(rhs)
        default: return false
        }
    }

    /// An inspection asks for no type, because that Help read moves the focus. Its `.unknown`
    /// is not a reading, so the type the poll read from this same named header stays. Otherwise
    /// the next poll, reading that type again, would count as an edit of the project.
    private func keepingPolledType(_ row: TrackState) -> TrackState {
        guard row.type == .unknown, let header = row.physicalBinding,
              let polled = tracks.first(where: { $0.physicalBinding?.matches(header) == true }),
              polled.name.utf8.elementsEqual(row.name.utf8) else { return row }
        var kept = row
        kept.type = polled.type
        return kept
    }

    private var trackRevisionWriter = "initial"
    /// Who last changed more than the selection, and what. A Select echo after it must not take its place.
    private var trackContentWriter = "initial"

    /// Every differing row, grouped by its fields: the first row alone hid the others.
    private static func trackDifference(_ old: [TrackState], _ new: [TrackState]) -> String {
        guard old.count == new.count else { return "count \(old.count)->\(new.count)" }
        var rowsByFields: [String: [Int]] = [:]
        for (i, rows) in zip(old, new).enumerated() {
            let (a, b) = rows
            var fields: [String] = []
            if a.id != b.id { fields.append("id") }
            if !a.name.utf8.elementsEqual(b.name.utf8) { fields.append("name") }
            if a.type != b.type { fields.append("type") }
            if a.isMuted != b.isMuted || a.isSoloed != b.isSoloed || a.isArmed != b.isArmed
                || a.isInputMonitoring != b.isInputMonitoring { fields.append("buttons") }
            if a.hideButtonReadback != b.hideButtonReadback { fields.append("hide") }
            if a.levelDB != b.levelDB { fields.append("level") }
            if a.pan != b.pan || a.panObserved != b.panObserved { fields.append("pan") }
            if a.automationMode != b.automationMode { fields.append("automation") }
            if a.color != b.color { fields.append("color") }
            if a.isStackHeader != b.isStackHeader || a.stackCollapsed != b.stackCollapsed { fields.append("stack") }
            if a.isSelected != b.isSelected { fields.append("selection") }
            if a.selectionReadback != b.selectionReadback { fields.append("selectionReadback") }
            if a.placeholder != b.placeholder || a.liveIdentityBacked != b.liveIdentityBacked { fields.append("identity") }
            if let lhs = a.physicalBinding, let rhs = b.physicalBinding {
                if !lhs.matches(rhs) { fields.append("binding_changed") }
            } else if (a.physicalBinding == nil) != (b.physicalBinding == nil) {
                fields.append(b.physicalBinding == nil ? "binding_lost" : "binding_added")
            }
            if !fields.isEmpty { rowsByFields[fields.joined(separator: "+"), default: []].append(i) }
        }
        guard !rowsByFields.isEmpty else { return "currently_equal" }
        return rowsByFields.sorted { $0.key < $1.key }.map { "\($0.key) rows=\($0.value)" }.joined(separator: "; ")
    }

    private static func stripDifference(_ old: [ChannelStripState], _ new: [ChannelStripState]) -> String {
        guard old.count == new.count else { return "count \(old.count)->\(new.count)" }
        var rowsByFields: [String: [Int]] = [:]
        for (i, rows) in zip(old, new).enumerated() {
            let (a, b) = rows
            var fields: [String] = []
            if a.name != b.name { fields.append("name") }
            if a.levelDB != b.levelDB || a.volumeReadback != b.volumeReadback { fields.append("volume") }
            if a.pan != b.pan || a.panReadback != b.panReadback { fields.append("pan") }
            if a.panModeObservation != b.panModeObservation { fields.append("pan_mode") }
            if a.input != b.input || a.inputObservation != b.inputObservation { fields.append("input") }
            if a.output != b.output || a.outputObservation != b.outputObservation { fields.append("output") }
            if a.sendEvidence != b.sendEvidence { fields.append("sends") }
            if a.pluginsSource != b.pluginsSource || a.pluginsFullyObserved != b.pluginsFullyObserved
                || a.plugins.count != b.plugins.count { fields.append("plugins") }
            if a.physicalBinding.map({ held in b.physicalBinding?.matches(held) == true }) ?? (b.physicalBinding == nil) == false {
                fields.append("binding")
            }
            if !fields.isEmpty { rowsByFields[fields.joined(separator: "+"), default: []].append(i) }
        }
        guard !rowsByFields.isEmpty else { return "currently_equal" }
        return rowsByFields.sorted { $0.key < $1.key }.map { "\($0.key) rows=\($0.value)" }.joined(separator: "; ")
    }

    private func advanceSectionRevision(_ section: CacheSectionID, writer: String = #function) {
        if section == .tracks {
            trackRevisionWriter = writer
            trackContentWriter = writer
        }
        lastContentChange[section] = sectionRevision(section) &+ 1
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
        updateTracks(newTracks, writer: #function)
    }

    private func updateTracks(_ newTracks: [TrackState], writer: String) {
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
        let equalPoll = tracks.count == newTracks.count && zip(tracks, newTracks).allSatisfy {
            Self.sameTrackContent($0, $1) && $0.selectionUnread == $1.selectionUnread
                && $0.isSelected == $1.isSelected && $0.selectionReadback == $1.selectionReadback
        }
        if equalPoll {
            sectionRevisions[.tracks, default: 0] += 1
        } else {
            advanceSectionRevision(.tracks, writer: "\(writer) change=\(Self.trackDifference(tracks, newTracks))")
        }
        tracks = newTracks
        tracksFetchedAt = Date()
        tracksProjectIdentity = currentProjectIdentity()
    }

    /// Applies `newTracks` only if the tracks section has not moved on since
    /// `observed` was captured before the read that produced it.
    @discardableResult
    func updateTracks(_ newTracks: [TrackState], ifCurrent observed: SectionVersion) -> Bool {
        guard accepts(observed, for: .tracks) else { return false }
        updateTracks(newTracks, writer: #function)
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
        updateTracks(newTracks, writer: #function)
        return sectionRevisions[.tracks, default: 0] != before
    }

    private var lastRail: AccessibilityChannel.RailDocument?
    private(set) var railIdentityUncertain = false

    var hasObservedRail: Bool { lastRail != nil }
    var hasUnsavedRail: Bool { lastRail != nil && lastRail?.path == nil }

    /// Never let unowned rows replace a previously identified project.

    func deferUnidentifiedRail(ifCurrent version: SectionVersion, ambiguous: Bool) -> Bool {
        guard ambiguous || lastRail != nil || currentProjectIdentity() != nil else { return false }
        if currentVersion(for: .tracks) == version { railIdentityUncertain = ambiguous }
        return true
    }

    /// Validate both versions before changing either. A replacement window
    /// at the same path also invalidates the previous mix and region inventory.
    func applyRail(_ rows: [TrackState], document: AccessibilityChannel.RailDocument,
                   tracksVersion: SectionVersion, projectVersion: SectionVersion) -> (project: Bool, tracks: Bool) {
        guard accepts(tracksVersion, for: .tracks), accepts(projectVersion, for: .project) else {
            return (false, false)
        }
        // An absent attribute in the very same saved window is not proof of a close.
        if document.path == nil, project.filePath != nil, lastRail?.sameWindow(as: document) != false {
            railIdentityUncertain = false
            return (false, false)
        }
        if project.filePath == document.path, lastRail?.sameWindow(as: document) == false {
            advanceProjectEpoch()
            clearProjectDependentState()
        }
        railIdentityUncertain = false
        lastRail = document
        updateProject(ProjectInfo(name: document.name, unsavedChanges: document.unsavedChanges,
            filePath: document.path, lastUpdated: Date()))
        return (true, applyTrackObservation(rows, ifCurrent: currentVersion(for: .tracks)))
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
        updateTracks(newTracks, writer: #function)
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
        let old = tracks[index]
        mutator(&tracks[index])
        if Self.sameTrackContent(old, tracks[index]) {
            sectionRevisions[.tracks, default: 0] += 1
            if old.isSelected != tracks[index].isSelected || old.selectionReadback != tracks[index].selectionReadback {
                trackRevisionWriter = #function
                lastTrackSelectionChange = sectionRevision(.tracks)
            }
        } else {
            advanceSectionRevision(.tracks, writer: "\(#function) index=\(index) change=\(Self.trackDifference([old], [tracks[index]]))")
        }
    }

    /// The control surface shows outputs and Aux strips behind the last track. Once a poll has read the
    /// track list, a lamp of such a strip may not lengthen it: the next poll would take the invented rows
    /// away again, and both count as a changed session.
    func surfaceMayWriteTrack(at index: Int) -> Bool {
        tracks.indices.contains(index) || !tracks.contains(where: \.liveIdentityBacked)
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
        let unchanged = tracks.indices.allSatisfy {
            !tracks[$0].selectionUnread && tracks[$0].isSelected == ($0 == index) && tracks[$0].selectionReadback == nil
        }
        for i in tracks.indices {
            tracks[i].isSelected = (i == index)
            tracks[i].selectionUnread = false
            tracks[i].selectionReadback = nil
        }
        sectionRevisions[.tracks, default: 0] += 1
        if !unchanged {
            trackRevisionWriter = #function
            lastTrackSelectionChange = sectionRevision(.tracks)
        }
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
        let equal = channelStrips.count == strips.count && zip(channelStrips, strips).allSatisfy { a, b in
            guard a.volumeReadback == b.volumeReadback, a.panReadback == b.panReadback,
                  a.sendEvidence == b.sendEvidence, a.sendRowLevels == b.sendRowLevels, a.pluginsFullyObserved == b.pluginsFullyObserved,
                  a.physicalBinding.map({ owner in b.physicalBinding?.matches(owner) == true }) ?? (b.physicalBinding == nil),
                  a.assignedSendControls.count == b.assignedSendControls.count,
                  zip(a.assignedSendControls, b.assignedSendControls).allSatisfy({ $0.matches($1) }),
                  a.typeLabelBinding.map({ owner in b.typeLabelBinding?.matches(owner) == true }) ?? (b.typeLabelBinding == nil),
                  a.inputSlotBinding.map({ owner in b.inputSlotBinding?.matches(owner) == true }) ?? (b.inputSlotBinding == nil)
            else { return false }
            return true
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let unchanged = equal && (try? encoder.encode(strips)).map { bytes in
            bytes == (try? encoder.encode(channelStrips))
        } == true
        channelStrips = strips
        mixerFetchedAt = Date()
        if unchanged { sectionRevisions[.mixer, default: 0] += 1 }
        else { advanceSectionRevision(.mixer) }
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
        ifCurrent observed: ProjectIdentity?,
        expectedEpoch: UInt64? = nil
    ) -> Bool {
        if let expectedEpoch, expectedEpoch != projectEpoch || railIdentityUncertain { return false }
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
        // Saving alone changes the window mark, without invalidating a retained plan.
        let equal = project.name.utf8.elementsEqual(info.name.utf8) && project.filePath == info.filePath
            && project.tempo == info.tempo && project.timeSignature == info.timeSignature
            && project.sampleRate == info.sampleRate && project.trackCount == info.trackCount
        project = info
        projectFetchedAt = Date()
        if equal { sectionRevisions[.project, default: 0] += 1 }
        else { advanceSectionRevision(.project) }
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
