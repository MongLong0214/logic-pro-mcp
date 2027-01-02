import Foundation
import Testing
@testable import LogicProMCP

@Test func testStateCacheTrackAndChannelStripAccessorsCoverSelectionAndExpansion() async {
    let cache = StateCache()

    await cache.updateTrack(at: 2) { track in
        track.name = "Lead Vox"
        track.type = .audio
        track.isSelected = true
        track.automationMode = .touch
    }
    await cache.changeLevel(strip: 2, to: "-6.0")

    let tracks = await cache.getTracks()
    #expect(tracks.count == 3)
    #expect(tracks[0].name == "Track 1")

    let selectedTrack = await cache.getSelectedTrack()
    #expect(selectedTrack?.id == 2)
    #expect(selectedTrack?.automationMode == .touch)

    let strip = await cache.getChannelStrip(at: 2)
    #expect(strip?.trackIndex == 2)
    #expect(strip?.levelDB == "-6.0")

    let missingTrack = await cache.getTrack(at: 9)
    let missingStrip = await cache.getChannelStrip(at: 9)
    #expect(missingTrack == nil)
    #expect(missingStrip == nil)
}

@Test func testStateCacheProjectRegionMarkerAndSnapshotModes() async {
    let cache = StateCache()
    let transport = TransportState(lastUpdated: Date(timeIntervalSinceNow: -2))
    let regions = [
        RegionState(
            id: "r1",
            name: "Verse",
            trackIndex: 1,
            startPosition: "1.1.1.1",
            endPosition: "9.1.1.1",
            length: "8 bars"
        )
    ]
    let markers = [MarkerState(id: 1, name: "Hook", position: "17.1.1.1")]
    let project = ProjectInfo(name: "Enterprise Mix", trackCount: 24)

    await cache.updateTransport(transport)
    await cache.updateRegions(regions, complete: true)
    await cache.updateMarkers(markers)
    await cache.updateProject(project)

    let idleSnapshot = await cache.snapshot()
    #expect(idleSnapshot.pollMode == "idle")
    #expect(idleSnapshot.regionCount == 1)
    #expect(idleSnapshot.markerCount == 1)
    #expect(idleSnapshot.projectName == "Enterprise Mix")
    #expect((idleSnapshot.transportAge ?? -1) >= 0)

    await cache.recordToolAccess()
    let activeSnapshot = await cache.snapshot()
    #expect(activeSnapshot.pollMode == "active")

    let cachedRegions = await cache.getRegions()
    let cachedMarkers = await cache.getMarkers()
    let cachedProject = await cache.getProject()
    let cachedTransport = await cache.getTransport()
    #expect(cachedRegions.count == 1)
    #expect(cachedMarkers.count == 1)
    #expect(cachedProject.name == "Enterprise Mix")
    #expect(cachedTransport.position == transport.position)
}

@Test func testStateCacheDisplayUpdatesCoverLowerRowAndBulkReplacement() async {
    let cache = StateCache()
    let initialDisplay = MCUDisplayState(
        upperRow: String(repeating: "U", count: 56),
        lowerRow: String(repeating: " ", count: 56)
    )
    await cache.updateMCUDisplay(initialDisplay)
    await cache.updateMCUDisplayRow(upper: false, text: "Kick", offset: 0x38)

    let updatedDisplay = await cache.getMCUDisplay()
    #expect(updatedDisplay.upperRow == String(repeating: "U", count: 56))
    #expect(updatedDisplay.lowerRow.hasPrefix("Kick"))
}

@Test func testStateCacheNegativeIndicesDoNotMutateState() async {
    let cache = StateCache()

    await cache.updateTrack(at: -1) { track in
        track.name = "Should Not Exist"
    }

    let tracks = await cache.getTracks()
    let strips = await cache.getChannelStrips()
    #expect(tracks.isEmpty)
    #expect(strips.isEmpty)
}

@Test func testStateCacheClearResetsTransport() async {
    let cache = StateCache()
    await cache.updateTransport(
        TransportState(
            isPlaying: true,
            isRecording: true,
            tempo: 128.5,
            position: "5.3.2.1"
        )
    )
    await cache.updateProject(ProjectInfo(name: "Stale Project", trackCount: 3))

    await cache.clearProjectState()

    let transport = await cache.getTransport()
    let project = await cache.getProject()
    #expect(!(transport.isPlaying))
    #expect(!(transport.isRecording))
    #expect(transport.position == "1.1.1.1")
    #expect(transport.tempo == 120.0)
    #expect(project.name == "")
}

@Test func testStateCacheSelectOnlyEnforcesSingleSelection() async {
    let cache = StateCache()
    await cache.updateTrack(at: 0) { $0.isSelected = true; $0.selectionReadback = true }
    await cache.updateTrack(at: 1) { $0.isSelected = true; $0.selectionReadback = true }
    await cache.updateTrack(at: 2) { $0.isSelected = true; $0.selectionReadback = true }

    await cache.selectOnly(trackAt: 1)

    let tracks = await cache.getTracks()
    #expect(!(tracks[0].isSelected))
    #expect(tracks[1].isSelected)
    #expect(!(tracks[2].isSelected))
    #expect(await cache.getSelectedTrack()?.id == 1)
    #expect(tracks.allSatisfy { $0.selectionReadback == nil }, "a synthesized selection is not an AX read")
}

@Test func testStateCacheBlockingDialogButtonsRoundTrip() async throws {
    // #432 — the blocking-dialog signal the poller caches must round-trip
    // through the actor-isolated accessors so both the resource audit read and
    // the poller pin can rely on it. Defaults to nil (no dialog).
    let cache = StateCache()
    #expect(await cache.getBlockingDialogButtons() == nil)

    await cache.updateBlockingDialogButtons(["Show Conflicts", "Ignore"])
    let stored = try #require(await cache.getBlockingDialogButtons())
    #expect(stored == ["Show Conflicts", "Ignore"])

    // Dismissal clears it back to nil (poller writes nil when no dialog is present).
    await cache.updateBlockingDialogButtons(nil)
    #expect(await cache.getBlockingDialogButtons() == nil)
}

@Test func testObservedProjectChooserAtomicallyClearsDocumentFlagsWithoutRepeatedRevisionChurn() async {
    let cache = StateCache()
    await cache.updateProject(ProjectInfo(
        name: "Stale Project",
        filePath: "/tmp/Stale Project.logicx"
    ))
    await cache.updateDocumentState(true)
    await cache.updateAXOccluded(true)
    await cache.updateBlockingDialogButtons(["Cancel"])

    let watched: [CacheSectionID] = [.project, .tracks]
    let before = await cache.captureBoundary(watching: watched)

    let changed = await cache.applyObservedProjectChooser()
    let afterFirst = await cache.captureBoundary(watching: watched)
    let hasDocument = await cache.getHasDocument()
    let axOccluded = await cache.getAXOccluded()

    #expect(changed)
    #expect(!hasDocument)
    #expect(!axOccluded)
    #expect(await cache.getBlockingDialogButtons() == nil)
    #expect(afterFirst != before)

    let repeated = await cache.applyObservedProjectChooser()
    let afterRepeated = await cache.captureBoundary(watching: watched)

    #expect(!repeated)
    #expect(afterRepeated == afterFirst)
}

@Test func railMarkChangesWithoutInvalidatingInspection() async throws {
    let cache = StateCache()
    let window = FakeAXRuntimeBuilder().element(1)
    let rows = [TrackState(id: 0, name: "Bass", type: .audio)]
    let saved = AccessibilityChannel.RailDocument(window: window, path: "/tmp/Song.logicx",
        rawDocument: nil, name: "Song", unsavedChanges: false)
    func apply(_ rail: AccessibilityChannel.RailDocument) async {
        let tracks = await cache.currentVersion(for: .tracks)
        let project = await cache.currentVersion(for: .project)
        _ = await cache.applyRail(rows, document: rail, tracksVersion: tracks, projectVersion: project)
    }
    await apply(saved)
    let capture = await SessionPopulationObservation.capture(cache: cache, targetRegistry: nil, fileReader: .unavailable)
    for mark in [true, false, nil] as [Bool?] {
        var rail = saved
        rail.unsavedChanges = mark
        await apply(rail)
        #expect(await cache.inspectionIsCurrent(capture))
        let result = try await ResourceHandlers.read(uri: "logic://project/info", cache: cache, router: ChannelRouter())
        let envelope = try #require(sharedJSONObject(sharedResourceText(result)))
        let data = try #require(envelope["data"] as? [String: Any])
        do {
            let held = data["unsavedChanges"] as? Bool == mark
            #expect(held)
        }
        do {
            let held = data.keys.contains("unsavedChanges") == (mark != nil)
            #expect(held)
        }
    }
}
