import Dispatch
import Foundation
import Testing
@testable import LogicProMCP

private final class BlockingTracksProbe: @unchecked Sendable {
    private let entryLock = NSLock()
    private var entered = false
    private let release = DispatchSemaphore(value: 0)

    func hasEntered() -> Bool {
        entryLock.lock()
        defer { entryLock.unlock() }
        return entered
    }

    func unblock() {
        release.signal()
    }

    func tracksResult() -> ChannelResult {
        entryLock.lock()
        entered = true
        entryLock.unlock()
        release.wait()
        return .success("[]")
    }
}

private final class ProjectChooserPollProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var chooser = false
    private var window = false
    private var windowReads = 0
    private var projectReads = 0
    private var trackReads = 0

    func setChooserVisible(_ visible: Bool) {
        lock.lock()
        chooser = visible
        lock.unlock()
    }

    func setWindowVisible(_ visible: Bool) {
        lock.lock()
        window = visible
        lock.unlock()
    }

    func observeChooser() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return chooser
    }

    func observeWindow() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        windowReads += 1
        return window
    }

    func recordProjectRead() {
        lock.lock()
        projectReads += 1
        lock.unlock()
    }

    func recordTrackRead() {
        lock.lock()
        trackReads += 1
        lock.unlock()
    }

    var counts: (window: Int, project: Int, tracks: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (windowReads, projectReads, trackReads)
    }
}

private actor CompletionProbe {
    private var completed = false

    func markCompleted() {
        completed = true
    }

    func isCompleted() -> Bool {
        completed
    }
}

private func waitUntil(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    pollIntervalNanoseconds: UInt64 = 5_000_000,
    condition: @escaping @Sendable () async -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now + .nanoseconds(Int64(timeoutNanoseconds))
    while ContinuousClock.now < deadline {
        if await condition() {
            return true
        }
        try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
    }
    return await condition()
}

private func makeStatePollerAccessibilityRuntime(
    projectInfoResult: ChannelResult,
    transportResult: ChannelResult = .success("{}"),
    tracksResult: ChannelResult = .success("[]"),
    trackStates: [TrackState]? = nil,
    mixerResult: ChannelResult = .success("[]"),
    markersResult: ChannelResult = .success("[]"),
    onProjectInfoRead: @escaping @Sendable () -> Void = {},
    onTracksRead: @escaping @Sendable () -> Void = {},
    onTrackStatesRead: @escaping @Sendable () -> Void = {}
) -> AccessibilityChannel.Runtime {
    .init(
        isTrusted: { true },
        isLogicProRunning: { true },
        appRoot: { nil },
        transportState: { transportResult },
        toggleTransportButton: { _ in .success("{}") },
        setTempo: { _ in .success("{}") },
        setCycleRange: { _ in .success("{}") },
        tracks: {
            onTracksRead()
            return tracksResult
        },
        trackStates: {
            onTrackStatesRead()
            return trackStates
        },
        selectedTrack: { .success("{}") },
        selectTrack: { _ in .success("{}") },
        setTrackToggle: { _, _ in .success("{}") },
        renameTrack: { _ in .success("{}") },
        mixerState: { mixerResult },
        channelStrip: { _ in .success("{}") },
        setMixerValue: { _, _ in .success("{}") },
        projectInfo: {
            onProjectInfoRead()
            return projectInfoResult
        },
        markers: { markersResult }
    )
}

@Test func testStatePollerPositiveChooserImmediatelyClearsDocumentWithoutProjectOrTrackReads() async {
    let cache = StateCache()
    await cache.updateProject(ProjectInfo(
        name: "Stale Project",
        filePath: "/tmp/Stale Project.logicx"
    ))
    await cache.updateDocumentState(true)
    await cache.updateAXOccluded(true)
    await cache.updateBlockingDialogButtons(["Stale"])

    let probe = ProjectChooserPollProbe()
    probe.setChooserVisible(true)
    probe.setWindowVisible(false)
    let channel = AccessibilityChannel(runtime: makeStatePollerAccessibilityRuntime(
        projectInfoResult: .error("unexpected project read"),
        tracksResult: .error("unexpected track read"),
        onProjectInfoRead: { probe.recordProjectRead() },
        onTracksRead: { probe.recordTrackRead() },
        onTrackStatesRead: { probe.recordTrackRead() }
    ))
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(
            hasVisibleWindow: { probe.observeWindow() },
            projectChooserVisible: { probe.observeChooser() }
        )
    )

    let first = await poller.refreshNowReceipt()
    let afterFirst = await cache.captureBoundary(watching: [.project, .tracks])
    let second = await poller.refreshNowReceipt()
    let afterSecond = await cache.captureBoundary(watching: [.project, .tracks])
    let hasDocument = await cache.getHasDocument()
    let axOccluded = await cache.getAXOccluded()

    #expect(first.changedSections == [ResourceCacheKey.document])
    #expect(second == .unchanged)
    #expect(!hasDocument)
    #expect(!axOccluded)
    #expect(await cache.getBlockingDialogButtons() == nil)
    #expect(afterSecond == afterFirst)
    #expect(probe.counts.window == 0)
    #expect(probe.counts.project == 0)
    #expect(probe.counts.tracks == 0)
}

@Test func testStatePollerPositiveChooserResetsWindowMissCounter() async {
    let cache = StateCache()
    let probe = ProjectChooserPollProbe()
    probe.setChooserVisible(false)
    probe.setWindowVisible(false)
    let channel = AccessibilityChannel(runtime: makeStatePollerAccessibilityRuntime(
        projectInfoResult: .error("unavailable")
    ))
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(
            hasVisibleWindow: { probe.observeWindow() },
            projectChooserVisible: { probe.observeChooser() }
        )
    )

    _ = await poller.refreshNowReceipt()
    _ = await poller.refreshNowReceipt()
    #expect(await cache.getHasDocument())

    probe.setChooserVisible(true)
    _ = await poller.refreshNowReceipt()
    await cache.updateDocumentState(true)
    probe.setChooserVisible(false)

    _ = await poller.refreshNowReceipt()
    _ = await poller.refreshNowReceipt()
    #expect(await cache.getHasDocument())
    _ = await poller.refreshNowReceipt()
    let hasDocumentAfterThreshold = await cache.getHasDocument()
    #expect(!hasDocumentAfterThreshold)
}

@Test func testStatePollerPositiveChooserResetsProjectAndTrackMissCounter() async {
    let cache = StateCache()
    let probe = ProjectChooserPollProbe()
    probe.setChooserVisible(false)
    probe.setWindowVisible(true)
    let channel = AccessibilityChannel(runtime: makeStatePollerAccessibilityRuntime(
        projectInfoResult: .error("unavailable"),
        tracksResult: .error("unavailable"),
        onProjectInfoRead: { probe.recordProjectRead() },
        onTracksRead: { probe.recordTrackRead() },
        onTrackStatesRead: { probe.recordTrackRead() }
    ))
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(
            hasVisibleWindow: { probe.observeWindow() },
            projectChooserVisible: { probe.observeChooser() }
        )
    )

    _ = await poller.refreshNowReceipt()
    _ = await poller.refreshNowReceipt()
    #expect(await cache.getHasDocument())

    probe.setChooserVisible(true)
    _ = await poller.refreshNowReceipt()
    await cache.updateDocumentState(true)
    probe.setChooserVisible(false)

    _ = await poller.refreshNowReceipt()
    _ = await poller.refreshNowReceipt()
    #expect(await cache.getHasDocument())
    _ = await poller.refreshNowReceipt()
    let hasDocumentAfterThreshold = await cache.getHasDocument()
    #expect(!hasDocumentAfterThreshold)
}

@Test func testStatePollerPreservesAXTrackIdentityProvenance() async {
    let cache = StateCache()
    let tracks = [TrackState(id: 0, name: "Untitled", type: .unknown, liveIdentityBacked: false)]
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Identity Test","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#),
            tracksResult: .success("invalid-json"),
            trackStates: tracks
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    let cached = await cache.getTracks()
    #expect(cached.count == 1)
    #expect(!cached[0].liveIdentityBacked)
}

@Test func testStatePollerUpdatesProjectInfoOnInitialPoll() async throws {
    let cache = StateCache()
    let projectPayload = """
    {"name":"Session A","sampleRate":48000,"bitDepth":24,"tempo":128,"timeSignature":"4/4","trackCount":18,"filePath":null,"lastUpdated":"2026-04-12T00:00:00Z"}
    """
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(projectInfoResult: .success(projectPayload))
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.start()
    try await Task.sleep(nanoseconds: 50_000_000)
    await poller.stop()

    let project = await cache.getProject()
    #expect(project.name == "Session A")
    #expect(project.sampleRate == 48000)
    #expect(project.trackCount == 18)
    #expect(!(await poller.isRunning))
}

@Test func testStatePollerPersistsValidatedCurrentDocumentPath() async throws {
    let cache = StateCache()
    let projectRoot = try makeExecTempDir()
    let project = try makeLogicxProject(in: projectRoot, named: "Poller Identity")
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Poller Identity","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-12T00:00:00Z"}"#)
        )
    )
    let metadataData = try PropertyListSerialization.data(
        fromPropertyList: ["NumberOfTracks": 1],
        format: .binary,
        options: 0
    )
    let reader = LogicProjectFileReader.Runtime(
        currentDocumentPath: { project.path },
        now: Date.init,
        readPlistData: { _ in metadataData },
        mtime: { _ in Date(timeIntervalSince1970: 1_700_000_000) },
        sleep: { _ in }
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(
            hasVisibleWindow: { true },
            projectFileReader: reader
        )
    )

    let refreshed = await poller.refreshNow()
    let cachedPath = await cache.getProject().filePath

    #expect(refreshed)
    #expect(cachedPath == project.path)
}

@Test func testStatePollerCachesBlockingDialogSignalFromRuntime() async throws {
    // #432 — every visible-window poll the poller samples the authoritative
    // AXLogicProElements.blockingDialogInfo() signal and caches its button titles,
    // so the cache-only logic://project/audit resource can surface the
    // export_blocked_by_modal_dialog blocker from the same source the tool uses.
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Modal","sampleRate":48000,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-07-16T00:00:00Z"}"#)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(
            hasVisibleWindow: { true },
            blockingDialogInfo: {
                AXLogicProElements.BlockingDialogInfo(
                    title: "Alert",
                    role: "AXDialog",
                    owningWindow: "Modal",
                    buttonTitles: ["Show Conflicts", "Ignore"],
                    recoveryAction: "Dismiss the blocking dialog (press Escape), then retry."
                )
            }
        )
    )

    await poller.refreshNow()

    let cached = try #require(await cache.getBlockingDialogButtons())
    #expect(cached == ["Show Conflicts", "Ignore"])
}

@Test func testStatePollerClearsCachedBlockingDialogSignalWhenAbsent() async {
    // #432 — when blockingDialogInfo() returns nil (no blocking modal) the poller
    // actively clears any prior cached signal, so the resource never reports a
    // phantom blocker after a dialog is dismissed.
    let cache = StateCache()
    // Seed a stale positive to prove the poll clears it rather than merely
    // leaving it untouched.
    await cache.updateBlockingDialogButtons(["Stale"])
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Clean","sampleRate":48000,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-07-16T00:00:00Z"}"#)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true }, blockingDialogInfo: { nil })
    )

    await poller.refreshNow()

    #expect(await cache.getBlockingDialogButtons() == nil)
}

@Test func testStatePollerIgnoresInvalidProjectPayloadsAndChannelErrors() async throws {
    let invalidCache = StateCache()
    let invalidChannel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(projectInfoResult: .success("{invalid-json"))
    )
    let invalidPoller = StatePoller(
        axChannel: invalidChannel,
        cache: invalidCache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await invalidPoller.start()
    try await Task.sleep(nanoseconds: 50_000_000)
    await invalidPoller.stop()

    let invalidProject = await invalidCache.getProject()
    #expect(invalidProject.name.isEmpty)

    let errorCache = StateCache()
    let errorChannel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(projectInfoResult: .error("unavailable"))
    )
    let errorPoller = StatePoller(
        axChannel: errorChannel,
        cache: errorCache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await errorPoller.start()
    await errorPoller.start()
    try await Task.sleep(nanoseconds: 50_000_000)
    await errorPoller.stop()

    let errorProject = await errorCache.getProject()
    #expect(errorProject.name.isEmpty)
}

@Test func testStatePollerRefreshNowPopulatesTransportTracksAndMixerFallbackState() async throws {
    let cache = StateCache()
    let transportPayload = """
    {"isPlaying":true,"isRecording":false,"isCycleEnabled":true,"isMetronomeEnabled":false,"tempo":123.5,"sampleRate":48000,"position":"3.1.1.1","timePosition":"00:00:12.000","lastUpdated":"2026-04-12T00:00:00Z"}
    """
    let tracksPayload = """
    [
      {"id":0,"name":"Audio 1","type":"audio","isMuted":false,"isSoloed":false,"isArmed":false,"isSelected":true,"level_db":"-7.0","pan":-0.1,"automationMode":"off","color":null},
      {"id":1,"name":"Synth 1","type":"software_instrument","isMuted":false,"isSoloed":false,"isArmed":false,"isSelected":false,"level_db":"-10.0","pan":0.2,"automationMode":"off","color":null}
    ]
    """
    let mixerPayload = """
    [
      {"trackIndex":0,"level_db":"-7.0","pan":-0.1,"sends":[],"input":null,"output":null,"eqEnabled":false,"plugins":[]},
      {"trackIndex":1,"level_db":"-10.0","pan":0.2,"sends":[],"input":null,"output":null,"eqEnabled":false,"plugins":[]}
    ]
    """
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success("{" + #""name":"Session B","sampleRate":48000,"bitDepth":24,"tempo":123.5,"timeSignature":"4/4","trackCount":2,"filePath":null,"lastUpdated":"2026-04-12T00:00:00Z""# + "}"),
            transportResult: .success(transportPayload),
            tracksResult: .success(tracksPayload),
            mixerResult: .success(mixerPayload)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    let transport = await cache.getTransport()
    let tracks = await cache.getTracks()
    let strips = await cache.getChannelStrips()
    let project = await cache.getProject()

    #expect(transport.isPlaying)
    #expect(transport.isCycleEnabled)
    #expect(transport.tempo == 123.5)
    #expect(tracks.count == 2)
    #expect(tracks.first?.name == "Audio 1")
    #expect((tracks.first?.isSelected)!)
    #expect(strips.count == 2)
    #expect(strips[1].pan == 0.2)
    #expect(project.name == "Session B")
    #expect(project.trackCount == 2)
}

@Test func testStatePollerClearsDocumentStateWhenNoVisibleWindow() async {
    let cache = StateCache()
    var project = ProjectInfo()
    project.name = "Old Session"
    project.trackCount = 3
    await cache.updateProject(project)
    await cache.updateTracks([TrackState(id: 0, name: "Old Track", type: .audio)])

    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(projectInfoResult: .error("unavailable"))
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { false })
    )

    // Post-hardening: a single missed window check no longer clears state —
    // 3 consecutive misses are required so transient AX glitches don't make
    // resource reads flap "no document open" during normal Logic UI motion.
    let firstMiss = await poller.refreshNow()
    let secondMiss = await poller.refreshNow()
    #expect(await cache.getHasDocument()) // still trusts cache after 2 misses
    let thirdMiss = await poller.refreshNow()
    #expect(!(await cache.getHasDocument())) // 3rd miss clears

    // #544 review MAJOR: `refreshNow()` must report whether the cache
    // actually advanced, not merely that the call returned. The first two
    // misses write nothing (below `failureThreshold`) and must report
    // `false`; only the 3rd call, which actually flips `hasDocument`, may
    // report `true`.
    #expect(!firstMiss)
    #expect(!secondMiss)
    #expect(thirdMiss)
}

/// #544 review MAJOR — exact reproduction from the adversarial review: a
/// `StatePoller` whose `Runtime.hasVisibleWindow` reports no window, called
/// ONCE with a fresh (zero-miss) poller. Pre-fix, `SystemDispatcher`
/// unconditionally reported `refreshed: true` for any call that reached this
/// point because `refreshNow()` returned `Void` — a completed call was
/// (wrongly) treated as evidence of a write. This pins the poller-level fix:
/// a single below-threshold miss writes nothing to the cache and must report
/// `false`.
@Test func testStatePollerRefreshNowReportsFalseForSingleBelowThresholdMiss() async {
    final class WindowCheckCounter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls = 0
        func hit() -> Bool {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            return false
        }
    }
    let counter = WindowCheckCounter()
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(projectInfoResult: .error("unavailable"))
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { counter.hit() })
    )

    let advanced = await poller.refreshNow()

    // Prove the fixture seam actually fired before trusting its result.
    #expect(counter.calls == 1)
    #expect(!advanced)
}

/// #544 review MAJOR — the positive case: a poll that actually reads and
/// caches fresh state must report `true`. Complements the false-path tests
/// above so the return value is pinned in both directions, not just the one
/// the report reproduced.
@Test func testStatePollerRefreshNowReportsTrueWhenItWritesFreshState() async {
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Fresh","sampleRate":48000,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    let advanced = await poller.refreshNow()

    #expect(advanced)
    #expect(await cache.getProject().name == "Fresh")
}

@Test func testStatePollerPopulatesMarkerCache() async {
    let cache = StateCache()
    let markerPayload = """
    [{"id":0,"name":"Intro","position":"1.1.1.1"},{"id":1,"name":"Verse","position":"9.1.1.1"},{"id":2,"name":"Chorus","position":"25.1.1.1"}]
    """
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Markers Test","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#),
            markersResult: .success(markerPayload)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    let markers = await cache.getMarkers()
    #expect(markers.count == 3)
    #expect(markers[0].name == "Intro")
    #expect(markers[1].name == "Verse")
    #expect(markers[2].position == "25.1.1.1")
}

@Test func testStatePollerPreservesClosedMarkerListFailureReason() async {
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Markers Test","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#),
            markersResult: .error(#"{"reason":"marker_list_not_open"}"#)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    #expect(await cache.getMarkerPollFailure() == .listNotOpen)
}

@Test func testStatePollerDoesNotCollapseOpenListRowFailureIntoClosedList() async {
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Markers Test","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#),
            markersResult: .error(#"{"reason":"marker_list_rows_unreadable"}"#)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    #expect(await cache.getMarkerPollFailure() == .rowsUnreadable)
}

@Test func testStatePollerDoesNotCollapseUnverifiedOpenListIntoClosedList() async {
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Markers Test","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#),
            markersResult: .error(#"{"reason":"marker_list_identity_unverified"}"#)
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    #expect(await cache.getMarkerPollFailure() == .identityUnverified)
}

@Test func testStatePollerClassifiesMalformedMarkerPayloadWithoutBlamingTheList() async {
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Markers Test","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#),
            markersResult: .success("{invalid-json")
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    #expect(await cache.getMarkerPollFailure() == .invalidPayload)
}

@Test func testStatePollerClearsMarkersWhenDocumentCloses() async {
    let cache = StateCache()
    await cache.updateMarkers([
        MarkerState(id: 0, name: "Stale", position: "1.1.1.1"),
    ])
    #expect(await cache.getMarkers().count == 1)

    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(projectInfoResult: .error("unavailable"))
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { false })
    )

    await poller.refreshNow()
    await poller.refreshNow()
    await poller.refreshNow()

    #expect(await cache.getMarkers().isEmpty)
}

@Test func testStatePollerIgnoresInvalidMarkerPayload() async {
    let cache = StateCache()
    let channel = AccessibilityChannel(
        runtime: makeStatePollerAccessibilityRuntime(
            projectInfoResult: .success(#"{"name":"Bad Markers","sampleRate":44100,"bitDepth":24,"tempo":120,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-16T00:00:00Z"}"#),
            markersResult: .success("{invalid-json")
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(hasVisibleWindow: { true })
    )

    await poller.refreshNow()

    #expect(await cache.getMarkers().isEmpty)
}

@Test func testStatePollerImmediateStopDoesNotAwaitBlockedPollCycle() async throws {
    let blocker = BlockingTracksProbe()
    let completion = CompletionProbe()
    let cache = StateCache()
    let projectPayload = """
    {"name":"Blocked Session","sampleRate":48000,"bitDepth":24,"tempo":128,"timeSignature":"4/4","trackCount":1,"filePath":null,"lastUpdated":"2026-04-12T00:00:00Z"}
    """
    let channel = AccessibilityChannel(
        runtime: .init(
            isTrusted: { true },
            isLogicProRunning: { true },
            hasVisibleWindow: { true },
            appRoot: { nil },
            transportState: { .success("{}") },
            toggleTransportButton: { _ in .success("{}") },
            setTempo: { _ in .success("{}") },
            setCycleRange: { _ in .success("{}") },
            tracks: { blocker.tracksResult() },
            selectedTrack: { .success("{}") },
            selectTrack: { _ in .success("{}") },
            setTrackToggle: { _, _ in .success("{}") },
            renameTrack: { _ in .success("{}") },
            mixerState: { .success("[]") },
            channelStrip: { _ in .success("{}") },
            setMixerValue: { _, _ in .success("{}") },
            projectInfo: { .success(projectPayload) },
            markers: { .success("[]") }
        )
    )
    let poller = StatePoller(
        axChannel: channel,
        cache: cache,
        runtime: .init(
            hasVisibleWindow: { true },
            sleep: { _ in try await Task.sleep(nanoseconds: 1_000) }
        )
    )

    await poller.start()
    #expect(try await waitUntil(timeoutNanoseconds: 5_000_000_000) { blocker.hasEntered() })

    let stopTask = Task {
        await poller.stopImmediately()
        await completion.markCompleted()
    }

    #expect(try await waitUntil { await completion.isCompleted() })
    #expect(!(await poller.isRunning))

    blocker.unblock()
    await stopTask.value
}

@Test func publicationLeavesToolIdleClockAlone() async throws {
    let cache = StateCache()
    let registry = ResourceSubscriptionRegistry()
    try await registry.subscribe(uri: "logic://tracks")
    let before = await cache.timeSinceLastToolAccess()
    await ResourceUpdateNotifier(registry: registry).publishChangedResources(
        cacheKeys: [.tracks], cache: cache, router: ChannelRouter()) { _ in }
    #expect(await cache.timeSinceLastToolAccess() >= before)
}
