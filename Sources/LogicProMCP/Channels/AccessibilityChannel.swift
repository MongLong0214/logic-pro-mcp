import ApplicationServices
import AppKit
import Foundation

/// Channel that reads and mutates Logic Pro state via the macOS Accessibility API.
/// Primary channel for state queries (transport, tracks, mixer) and UI mutations
/// (clicking mute/solo buttons, reading fader values, etc.)
actor AccessibilityChannel: Channel, GotoPlaybackObserver {
    let id: ChannelID = .accessibility
    private let runtime: Runtime
    private let regionClipboard = RegionClipboard()
    private var tempoGeneration: TempoGeneration?
    nonisolated var guardsControlWrites: Bool { runtime.observesWriteEffects }
    /// Accessibility reads block their thread until Logic answers. On a queue of its own this actor never holds a
    /// Swift concurrency thread that the protocol handlers need (#1906).
    private let executorQueue = DispatchSerialQueue(label: "logic-pro-mcp.AccessibilityChannel")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    // T4: actor state for scanLibraryAll orchestration
    private var axInventoryOperationInProgress: Bool = false
    // v3.1.0 (T6) — split the single `lastScan` into three source-keyed caches.
    // Panel scans certify Panel presence; disk scans provide the full local
    // candidate catalog; `lastScan` remains populated for legacy callers that
    // only ask for "any recent scan". Held outside actor isolation so a
    // resolve_path lookup does not queue behind synchronous AX work on this
    // actor; see `execute`.
    private let libraryScans = LibraryScanCache()

    /// #1606: routed operations waiting to enter this actor. Background polling reads it at its
    /// existing stop points and yields, so a user operation never waits behind a whole walk.
    final class WaitingOperations: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func enter() { lock.lock(); count += 1; lock.unlock() }
        func leave() { lock.lock(); count -= 1; lock.unlock() }
        var any: Bool { lock.lock(); defer { lock.unlock() }; return count > 0 }
    }
    private let waitingOperations = WaitingOperations()
    nonisolated var hasWaitingOperation: Bool { waitingOperations.any }

    /// #1606: the one door every non-private entry into this actor goes through. A caller other
    /// than the background poller is counted from before it queues until it gets in, so a running
    /// background walk sees it at its next stop point and yields.
    nonisolated func admitted<T: Sendable>(
        _ work: @Sendable (isolated AccessibilityChannel) async throws -> T
    ) async rethrows -> T {
        let counted = AXActorOccupancy.owner != AXActorOccupancy.backgroundPoller
        if counted { waitingOperations.enter() }
        return try await enterAdmitted(counted: counted, work)
    }

    private func enterAdmitted<T: Sendable>(
        counted: Bool, _ work: @Sendable (isolated AccessibilityChannel) async throws -> T
    ) async rethrows -> T {
        if counted { waitingOperations.leave() }
        // Every operation enters here, so its own deadline is applied here.
        let holder = OperationTraceContext.current
        holder?.beginActorHold()
        defer { holder?.endActorHold() }
        return try await work(self)
    }

    enum MixerTarget {
        case volume
        case pan
    }

    struct PluginInsertSpec: Sendable {
        let canonicalName: String
        let aliases: [String]
        let menuPaths: [[String]]

        func matches(_ observed: String) -> Bool {
            let normalizedObserved = Self.normalize(observed)
            return aliases.map(Self.normalize).contains(normalizedObserved)
        }

        private static func normalize(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    static func managedMIDIImportDirectoryPrefixes() -> [String] {
        [SMFWriter.temporaryDirectoryPrefix()]
    }

    static func validatedMIDIImportPath(_ path: String) -> String? {
        guard path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }

        let requestedURL = URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard requestedURL.pathExtension.lowercased() == "mid" else { return nil }

        guard SMFWriter.isManagedTemporaryMIDIFile(requestedURL.path) else { return nil }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: requestedURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return nil }
        return requestedURL.path
    }

    struct Runtime: @unchecked Sendable {
        let isTrusted: @Sendable () -> Bool
        let isLogicProRunning: @Sendable () -> Bool
        let hasVisibleWindow: @Sendable () -> Bool
        let appRoot: @Sendable () -> AXUIElement?
        let transportState: @Sendable () -> ChannelResult
        let toggleTransportButton: @Sendable (String) -> ChannelResult
        let toggleStepInputKeyboard: @Sendable () -> ChannelResult
        let setTempo: @Sendable ([String: String]) -> ChannelResult
        let setCycleRange: @Sendable ([String: String]) -> ChannelResult
        let tracks: @Sendable () -> ChannelResult
        let trackStates: @Sendable () -> [TrackState]?
        /// #1079: the track-state read the background poll makes. It asks `stop` before each
        /// header and, once `stop` says so, gives up the rest of the walk (`yielded`, no states).
        /// Measured 2026-10-02: reading AXHelp of a track header's elements, as `inferTrackType`
        /// does for every header, ended an inline track rename at once, so a walk already under
        /// way when the user starts typing must stop at the next header, not at the next read of
        /// the cycle. The default, for a runtime that does not set it, reads `trackStates` and never
        /// stops.
        let trackStatesStopping: @Sendable (@escaping @Sendable () -> Bool) -> RailRead
        let selectedTrack: @Sendable () -> ChannelResult
        let selectTrack: @Sendable ([String: String]) async -> ChannelResult
        let setTrackToggle: @Sendable ([String: String], String) -> ChannelResult
        let renameTrack: @Sendable ([String: String]) -> ChannelResult
        let sortTracks: @Sendable ([String: String]) -> ChannelResult
        let mixerState: @Sendable () -> ChannelResult
        let mixerStates: (@Sendable (@escaping @Sendable () -> Bool) -> (states: [ChannelStripState]?, yielded: Bool))?
        let channelStrip: @Sendable ([String: String]) -> ChannelResult
        let setMixerValue: @Sendable ([String: String], MixerTarget) -> ChannelResult
        let projectInfo: @Sendable () -> ChannelResult
        let markers: @Sendable () -> ChannelResult
        let openMarkerList: @Sendable () async -> ChannelResult
        let createMarker: @Sendable ([String: String]) async -> ChannelResult
        let renameMarker: @Sendable ([String: String]) async -> ChannelResult
        let deleteMarker: @Sendable ([String: String]) async -> ChannelResult
        let importMIDIFile: @Sendable (String) async -> ChannelResult
        let confirmNewTrackDialog: @Sendable () -> Void
        let canPostEvents: @Sendable () -> Bool
        /// Brings Logic to the front for set_instrument's Library drive; from the injected
        /// process runtime, so a test never reaches the real app.
        let activateLogicPro: @Sendable () -> Bool
        /// The Library panel's mouse runtime; nil = inert (no clicks). Production passes it.
        let libraryRuntime: LibraryAccessor.Runtime?
        /// Menu actuators for plug-in insert; nil = inert. Production passes them.
        let menuActuators: MenuClickActuators?
        /// The front-document path read for the verified plug-in gates; nil = reads nothing.
        let frontDocumentPath: FrontDocumentPathProvider?
        let scanLibraryDisk: @Sendable () throws -> LibraryRoot
        // v3.1.5 AppleScript-primary helpers (markersAppleScript /
        // projectInfoAppleScript / tracksAppleScript) removed in v3.1.8 —
        // see Issue #7. The dictionary terms they relied on (tracks /
        // markers / tempo) don't exist in Logic 12.x; the project-file
        // fallback now lives in `ResourceHandlers.read*`.
        let logicRuntime: AXLogicProElements.Runtime
        let observesWriteEffects: Bool
        let observationMouseRuntime: AXMouseHelper.Runtime?

        init(
            isTrusted: @escaping @Sendable () -> Bool,
            isLogicProRunning: @escaping @Sendable () -> Bool,
            hasVisibleWindow: @escaping @Sendable () -> Bool = { true },
            appRoot: @escaping @Sendable () -> AXUIElement?,
            transportState: @escaping @Sendable () -> ChannelResult,
            toggleTransportButton: @escaping @Sendable (String) -> ChannelResult,
            toggleStepInputKeyboard: @escaping @Sendable () -> ChannelResult = { .error("toggleStepInputKeyboard not wired") },
            setTempo: @escaping @Sendable ([String: String]) -> ChannelResult,
            setCycleRange: @escaping @Sendable ([String: String]) -> ChannelResult,
            tracks: @escaping @Sendable () -> ChannelResult,
            trackStates: @escaping @Sendable () -> [TrackState]? = { nil },
            trackStatesStopping: (@Sendable (@escaping @Sendable () -> Bool) -> (states: [TrackState]?, yielded: Bool))? = nil,
            pollRail: (@Sendable (@escaping @Sendable () -> Bool) -> RailRead)? = nil,
            selectedTrack: @escaping @Sendable () -> ChannelResult,
            selectTrack: @escaping @Sendable ([String: String]) async -> ChannelResult,
            setTrackToggle: @escaping @Sendable ([String: String], String) -> ChannelResult,
            renameTrack: @escaping @Sendable ([String: String]) -> ChannelResult,
            sortTracks: @escaping @Sendable ([String: String]) -> ChannelResult = { _ in .error("sortTracks not wired") },
            mixerState: @escaping @Sendable () -> ChannelResult,
            mixerStates: (@Sendable (@escaping @Sendable () -> Bool) -> (states: [ChannelStripState]?, yielded: Bool))? = nil,
            channelStrip: @escaping @Sendable ([String: String]) -> ChannelResult,
            setMixerValue: @escaping @Sendable ([String: String], MixerTarget) -> ChannelResult,
            projectInfo: @escaping @Sendable () -> ChannelResult,
            markers: @escaping @Sendable () -> ChannelResult = { .success("[]") },
            openMarkerList: @escaping @Sendable () async -> ChannelResult = { .error("openMarkerList not wired") },
            createMarker: @escaping @Sendable ([String: String]) async -> ChannelResult = { _ in .error("createMarker not wired") },
            renameMarker: @escaping @Sendable ([String: String]) async -> ChannelResult = { _ in .error("renameMarker not wired") },
            deleteMarker: @escaping @Sendable ([String: String]) async -> ChannelResult = { _ in .error("deleteMarker not wired") },
            importMIDIFile: @escaping @Sendable (String) async -> ChannelResult = { _ in .error("importMIDIFile not wired") },
            confirmNewTrackDialog: @escaping @Sendable () -> Void = {
                AccessibilityChannel.sendReturnKey()
            },
            canPostEvents: @escaping @Sendable () -> Bool = {
                CGPreflightPostEventAccess()
            },
            // Production builds this runtime through the factory below, which passes the process
            // runtime's activation; this default only serves direct constructions in tests, which
            // must never activate the real app.
            activateLogicPro: @escaping @Sendable () -> Bool = { true },
            libraryRuntime: LibraryAccessor.Runtime? = nil,
            menuActuators: MenuClickActuators? = nil,
            frontDocumentPath: FrontDocumentPathProvider? = nil,
            scanLibraryDisk: @escaping @Sendable () throws -> LibraryRoot = {
                try LibraryDiskScanner.scan()
            },
            logicRuntime: AXLogicProElements.Runtime = .production,
            observesWriteEffects: Bool = false,
            observationMouseRuntime: AXMouseHelper.Runtime? = nil
        ) {
            self.isTrusted = isTrusted
            self.isLogicProRunning = isLogicProRunning
            self.hasVisibleWindow = hasVisibleWindow
            self.appRoot = appRoot
            self.transportState = transportState
            self.toggleTransportButton = toggleTransportButton
            self.toggleStepInputKeyboard = toggleStepInputKeyboard
            self.setTempo = setTempo
            self.setCycleRange = setCycleRange
            self.tracks = tracks
            self.trackStates = trackStates
            self.trackStatesStopping = pollRail ?? { stop in
                let read = trackStatesStopping?(stop) ?? (trackStates(), false)
                return (read.0, read.1, nil, false)
            }
            self.selectedTrack = selectedTrack
            self.selectTrack = selectTrack
            self.setTrackToggle = setTrackToggle
            self.renameTrack = renameTrack
            self.sortTracks = sortTracks
            self.mixerState = mixerState
            self.mixerStates = mixerStates
            self.channelStrip = channelStrip
            self.setMixerValue = setMixerValue
            self.projectInfo = projectInfo
            self.markers = markers
            self.openMarkerList = openMarkerList
            self.createMarker = createMarker
            self.renameMarker = renameMarker
            self.deleteMarker = deleteMarker
            self.importMIDIFile = importMIDIFile
            self.confirmNewTrackDialog = confirmNewTrackDialog
            self.canPostEvents = canPostEvents
            self.activateLogicPro = activateLogicPro
            self.libraryRuntime = libraryRuntime
            self.menuActuators = menuActuators
            self.frontDocumentPath = frontDocumentPath
            self.scanLibraryDisk = scanLibraryDisk
            self.logicRuntime = logicRuntime
            self.observesWriteEffects = observesWriteEffects
            self.observationMouseRuntime = observationMouseRuntime
        }

        static func axBacked(
            isTrusted: @escaping @Sendable () -> Bool = AXIsProcessTrusted,
            isLogicProRunning: @escaping @Sendable () -> Bool = { ProcessUtils.isLogicProRunning },
            hasVisibleWindow: @escaping @Sendable () -> Bool = { ProcessUtils.hasVisibleWindow() },
            logicRuntime: AXLogicProElements.Runtime = .production,
            trackRenameMouseRuntime: AXMouseHelper.Runtime = .production,
            trackToggleKeyRuntime: AXMouseHelper.Runtime = .production,
            observationMouseRuntime: AXMouseHelper.Runtime? = nil,
            processRuntime: ProcessUtils.Runtime = .production,
            confirmNewTrackDialog: @escaping @Sendable () -> Void = {
                AccessibilityChannel.sendReturnKey()
            },
            canPostEvents: @escaping @Sendable () -> Bool = {
                CGPreflightPostEventAccess()
            },
            scanLibraryDisk: @escaping @Sendable () throws -> LibraryRoot = {
                try LibraryDiskScanner.scan()
            },
            libraryRuntime: LibraryAccessor.Runtime? = nil,
            menuActuators: MenuClickActuators? = nil,
            frontDocumentPath: FrontDocumentPathProvider? = nil,
            // Activation for set_instrument / Library open; nil activates nothing. Production
            // passes the real one (a test that relies on the defaults must never activate Logic).
            activateLogicPro: (@Sendable () -> Bool)? = nil,
            // Production passes the real Set Locators dialog script; a direct construction (tests)
            // runs nothing.
            runCycleRangeFallback: @escaping @Sendable (String, String) -> Bool = { _, _ in false }
        ) -> Runtime {
            Runtime(
                isTrusted: isTrusted,
                isLogicProRunning: isLogicProRunning,
                hasVisibleWindow: hasVisibleWindow,
                appRoot: { AXLogicProElements.appRoot(runtime: logicRuntime) },
                transportState: { AccessibilityChannel.defaultGetTransportState(runtime: logicRuntime) },
                toggleTransportButton: {
                    AccessibilityChannel.defaultToggleTransportButton(
                        named: $0,
                        runtime: logicRuntime
                    )
                },
                toggleStepInputKeyboard: {
                    AccessibilityChannel.defaultToggleStepInputKeyboard(runtime: logicRuntime)
                },
                setTempo: { params in
                    // Showing the Tempo List moves the keyboard focus into its table, and it stays there when the
                    // pane is hidden again (native qualification on Logic 13.0, 2026-12-23).
                    AccessibilityChannel.withFocusRestored(runtime: logicRuntime) {
                        AccessibilityChannel.defaultSetTempo(params: params, runtime: logicRuntime)
                    }
                },
                setCycleRange: {
                    // Keep the old wire name for a typed refusal. An unsupported
                    // operation must never drive the Set Locators dialog.
                    let spec = OperationRegistry.spec(tool: "logic_transport", command: "set_cycle_range")
                    return AccessibilityChannel.defaultSetCycleRange(
                        params: $0, runtime: logicRuntime, allowWrite: spec != nil && spec?.availability != .unsupported,
                        runFallback: runCycleRangeFallback)
                },
                tracks: { AccessibilityChannel.defaultGetTracks(runtime: logicRuntime) },
                trackStates: { AccessibilityChannel.defaultGetTrackStates(runtime: logicRuntime) },
                pollRail: { stop in
                    AccessibilityChannel.defaultGetTrackStates(runtime: logicRuntime,
                        preferringShallowExactRail: true, observingDocument: true, stoppingWhen: stop)
                },
                selectedTrack: { AccessibilityChannel.defaultGetSelectedTrack(runtime: logicRuntime) },
                selectTrack: {
                    await AccessibilityChannel.defaultSelectTrack(params: $0, runtime: logicRuntime,
                                                                  processRuntime: processRuntime)
                },
                setTrackToggle: {
                    AccessibilityChannel.defaultSetTrackToggle(
                        params: $0,
                        button: $1,
                        runtime: logicRuntime,
                        keyRuntime: trackToggleKeyRuntime,
                        processRuntime: processRuntime
                    )
                },
                renameTrack: {
                    ExactTrackNameAdapter.recordCoupledNameFocusTransport(mouse: trackRenameMouseRuntime,
                        canPostEvents: canPostEvents)
                    return AccessibilityChannel.defaultRenameTrack(
                        params: $0,
                        runtime: logicRuntime,
                        mouseRuntime: trackRenameMouseRuntime,
                        processRuntime: processRuntime
                    )
                },
                sortTracks: { AccessibilityChannel.defaultSortTracks(params: $0, runtime: logicRuntime) },
                mixerState: { AccessibilityChannel.defaultGetMixerState(runtime: logicRuntime) },
                mixerStates: { AccessibilityChannel.defaultGetMixerStates(runtime: logicRuntime, stoppingWhen: $0) },
                channelStrip: { AccessibilityChannel.defaultGetChannelStrip(params: $0, runtime: logicRuntime) },
                setMixerValue: { AccessibilityChannel.defaultSetMixerValue(params: $0, target: $1, runtime: logicRuntime) },
                projectInfo: { AccessibilityChannel.defaultGetProjectInfo(runtime: logicRuntime) },
                markers: { AccessibilityChannel.defaultGetMarkers(runtime: logicRuntime) },
                openMarkerList: { await AccessibilityChannel.defaultOpenMarkerList(runtime: logicRuntime) },
                createMarker: { params in
                    // The dispatcher opens the list for this operation and releases it itself.
                    await AccessibilityChannel.defaultCreateMarker(
                        toBeNamed: params["to_be_named"] == "true", runtime: logicRuntime)
                },
                renameMarker: { params in
                    await AccessibilityChannel.withMarkerListRestored(runtime: logicRuntime) {
                        await AccessibilityChannel.defaultRenameMarker(params: params, runtime: logicRuntime, bringForward: {
                            guard let activateLogicPro else { return }
                            _ = FrontmostGate.prepare(isFrontmost: { ProcessUtils.logicIsTheFocusedApplication() },
                                                      activate: activateLogicPro, sleepMicros: { usleep($0) })
                        })
                    }
                },
                deleteMarker: { params in
                    await AccessibilityChannel.withMarkerListRestored(runtime: logicRuntime) {
                        await AccessibilityChannel.defaultDeleteMarker(
                            index: Int(params["index"] ?? "") ?? -1,
                            runtime: logicRuntime
                        )
                    }
                },
                importMIDIFile: { await AccessibilityChannel.defaultImportMIDIFile(path: $0, runtime: logicRuntime) },
                confirmNewTrackDialog: confirmNewTrackDialog,
                canPostEvents: canPostEvents,
                activateLogicPro: activateLogicPro ?? { true },
                libraryRuntime: libraryRuntime,
                menuActuators: menuActuators,
                frontDocumentPath: frontDocumentPath,
                scanLibraryDisk: scanLibraryDisk,
                logicRuntime: logicRuntime,
                observesWriteEffects: true,
                observationMouseRuntime: observationMouseRuntime
            )
        }

        static let production = Runtime.axBacked(observationMouseRuntime: .production, libraryRuntime: .production,
                                                  menuActuators: .production,
                                                  frontDocumentPath: liveFrontDocumentPath,
                                                  activateLogicPro: { ProcessUtils.Runtime.production.activateLogicPro() },
                                                  runCycleRangeFallback: AccessibilityChannel.runCycleRangeFallbackScript)
    }

    /// #1565: what holds this actor now and what held it recently (`AXActorOccupancy`).
    let occupancy = AXActorOccupancy()

    init(runtime: Runtime = .production) {
        self.runtime = runtime
    }

    nonisolated func readTrackStates() async -> [TrackState]? {
        await admitted { $0.readTrackStatesAdmitted() }
    }

    private func readTrackStatesAdmitted() -> [TrackState]? {
        let token = occupancy.enter("track.read_track_states")
        defer { occupancy.exit(token) }
        return runtime.trackStates()
    }

    nonisolated func readMixerStates(
        stoppingWhen stop: @escaping @Sendable () -> Bool
    ) async -> (states: [ChannelStripState]?, yielded: Bool, provided: Bool) {
        await admitted { $0.readMixerStatesAdmitted(stoppingWhen: stop) }
    }

    private func readMixerStatesAdmitted(stoppingWhen stop: @escaping @Sendable () -> Bool) -> (states: [ChannelStripState]?, yielded: Bool, provided: Bool) {
        guard let reader = runtime.mixerStates else { return (nil, false, false) }
        let token = occupancy.enter("mixer.read_mixer_states")
        defer { occupancy.exit(token) }
        let result = reader(stop)
        return (result.states, result.yielded, true)
    }

    /// Hide View deliberately retires the expanded population's track bindings
    /// before its inverse. A fresh held-selection challenge on the restored rail
    /// may renew only rows carrying the exact same AX header; newly hidden rows
    /// remain unbound. Names and ordinals never participate in the transfer.
    static func reconciledHiddenViewAssociations(
        expandedTracks: [TrackState],
        restoredTracks: [TrackState],
        restoredStrips: [ChannelStripState],
        renewedPairs: [HeldSelectionAssociation.Pair]
    ) -> (tracks: [TrackState], strips: [ChannelStripState], pairs: [HeldSelectionAssociation.Pair])? {
        guard !renewedPairs.isEmpty,
              restoredTracks.allSatisfy({ $0.physicalBinding != nil }),
              restoredStrips.allSatisfy({ $0.physicalBinding != nil }) else { return nil }
        let restoredBindings = restoredTracks.compactMap(\.physicalBinding)
        var tracks = expandedTracks
        for index in tracks.indices {
            guard let expanded = tracks[index].physicalBinding else { return nil }
            let matches = restoredBindings.filter {
                CFEqual($0.window, expanded.window) && CFEqual($0.header, expanded.header)
                    && $0.document.utf8.elementsEqual(expanded.document.utf8)
            }
            if matches.count == 1 {
                tracks[index].physicalBinding = matches[0]
            } else if expanded.exposure != nil {
                // This row existed only while the owned exposure was active.
                tracks[index].physicalBinding = nil
            } else { return nil }
        }
        guard restoredBindings.allSatisfy({ restored in
            tracks.filter({ $0.physicalBinding?.matches(restored) == true }).count == 1
        }) else { return nil }
        let pairs = renewedPairs.filter { pair in
            tracks.filter({ $0.physicalBinding?.matches(pair.track) == true }).count == 1
                && restoredStrips.filter({ $0.physicalBinding?.matches(pair.strip) == true }).count == 1
        }
        guard pairs.count == renewedPairs.count else { return nil }
        return (tracks, restoredStrips, pairs)
    }

    /// Request-owned, read-only population collection. The bound window and physical rows,
    /// not cache counts or equal display names, bracket each attempt.
    nonisolated func readFreshSessionPopulation(
        request: SessionPopulationObservation.Request,
        fileReader: LogicProjectFileReader.Runtime,
        navigationProject: TargetDescriptor? = nil,
        navigationReferenceIsCurrent: @escaping @Sendable () async -> Bool = { true },
        associationReadbackBoundary: @escaping @Sendable () async -> StateCache.CaptureBoundary? = { nil },
        readFocusScope: OwnedTrackStackObservationNavigation.ReadFocusScope? = nil,
        stoppingBeforeAXRead stopBeforeAXRead: (@Sendable () -> Bool)? = nil,
        stoppingWhen stop: @escaping @Sendable () -> Bool
    ) async throws -> SessionPopulationObservation.FreshPopulation {
        try await admitted {
            try await $0.readFreshSessionPopulationAdmitted(
                request: request, fileReader: fileReader, navigationProject: navigationProject,
                navigationReferenceIsCurrent: navigationReferenceIsCurrent,
                associationReadbackBoundary: associationReadbackBoundary,
                readFocusScope: readFocusScope, stoppingBeforeAXRead: stopBeforeAXRead, stoppingWhen: stop)
        }
    }

    private func readFreshSessionPopulationAdmitted(
        request: SessionPopulationObservation.Request,
        fileReader: LogicProjectFileReader.Runtime,
        navigationProject: TargetDescriptor? = nil,
        navigationReferenceIsCurrent: @escaping @Sendable () async -> Bool = { true },
        associationReadbackBoundary: @escaping @Sendable () async -> StateCache.CaptureBoundary? = { nil },
        readFocusScope: OwnedTrackStackObservationNavigation.ReadFocusScope? = nil,
        stoppingBeforeAXRead stopBeforeAXRead: (@Sendable () -> Bool)? = nil,
        stoppingWhen stop: @escaping @Sendable () -> Bool
    ) async throws -> SessionPopulationObservation.FreshPopulation {
        try SessionPopulationObservation.requireOwnedAcquisition()
        defer { readFocusScope?.retain(nil) }
        let acquisitionStart = ContinuousClock.now
        let regionSelection = request.allowUINavigation && request.domains.contains(.associations)
            ? InspectionRegionSelection(runtime: runtime.logicRuntime) : nil
        var navigation: OwnedMixerObservationNavigation?
        var stackNavigation: OwnedTrackStackObservationNavigation?
        var originalPresentation: SessionPopulationObservation.FreshPopulation?
        var reusesAssociationPresentation = false
        var routingPresentationRenewal: OriginalHeaderSourceRenewal?
        var association: HeldSelectionAssociation?
        var hiddenViewAssociationCaptureAttempted = false
        var hiddenViewAssociationPairs: [HeldSelectionAssociation.Pair] = []
        var routingEffects = SessionPopulationObservation.UIEffects()
        var exposedMixerEndEffects = SessionPopulationObservation.UIEffects()
        // Where the Mixer went while undrawn strips were shown. Kept apart from the other effects: only the
        // last check of the layout says whether it came back.
        var drawEffects = SessionPopulationObservation.UIEffects()
        var routingScope: HeldSelectionAssociation?
        var associationFocusPreparation: Bool?
        if request.allowUINavigation, (request.domains.contains(.routing) || request.domains.contains(.strips)),
           !request.domains.contains(.associations),
           case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime.logicRuntime) {
            // Reuse this routing reader's exact existing focus witnesses, not
            // a different track-acquisition contract. No selection/write authority.
            readFocusScope?.retainPassiveRouting(in: window, logic: runtime.logicRuntime,
                includingHeader: request.domains == [.routing])
        }
        var entryEffects = SessionPopulationObservation.UIEffects()
        if request.allowUINavigation || request.inspectionReport, request.domains.contains(.associations),
           case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime.logicRuntime),
           let candidate = HeldSelectionAssociation.enteringSelection(window: window, logic: runtime.logicRuntime,
                expectedProject: navigationProject, requiresProjectReference: request.projectRef != nil,
                mayMove: { request.allowUINavigation && !stop() }, effects: &entryEffects) {
            association = candidate
            readFocusScope?.retainAssociation(candidate)
        }
        let originalMixerLayout = request.allowUINavigation ? association?.mixerLayout() : nil
        if !request.allowUINavigation, request.needsTracks, !request.needsStrips,
           case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime.logicRuntime) {
            readFocusScope?.retainPassiveMixer(in: window, logic: runtime.logicRuntime)
        }
        if request.allowUINavigation, request.needsTracks, request.needsStrips,
           association == nil, runtime.canPostEvents(), let mouse = runtime.observationMouseRuntime,
           case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime.logicRuntime),
           let candidate = OwnedTrackStackObservationNavigation(window: window, logic: runtime.logicRuntime, mouse: mouse,
                expectedProject: navigationProject, requiresProjectReference: request.projectRef != nil,
                referenceIsCurrent: navigationReferenceIsCurrent) {
            // Hold the same original passive control before the Mixer baseline
            // consults its focus guard. No disclosure is changed until that
            // baseline and the existing matching-window checks succeed.
            stackNavigation = candidate
            readFocusScope?.retain(candidate)
        }
        if request.allowUINavigation, request.needsStrips,
           case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime.logicRuntime) {
            if association == nil {
                originalPresentation = try readPresentationBaseline(stoppingWhen: stopBeforeAXRead ?? stop)
            }
            navigation = OwnedMixerObservationNavigation(
                window: window, runtime: runtime.logicRuntime,
                expectedProject: navigationProject, requiresProjectReference: request.projectRef != nil,
                referenceIsCurrent: navigationReferenceIsCurrent)
            // An eligible association already holds the exposed Mixer and its
            // original physical path. A second whole-window discovery is not a
            // reveal prerequisite; later population and custody checks remain.
            if association == nil, let navigation {
                await navigation.reveal(stoppingWhen: stop)
                if navigation.effects.navigationPerformed, navigation.effects.reason == nil,
                   request.domains.contains(.associations), !stop(), await navigationReferenceIsCurrent(),
                   let candidate = HeldSelectionAssociation(window: window, logic: runtime.logicRuntime,
                       expectedProject: navigationProject, requiresProjectReference: request.projectRef != nil,
                       allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true) {
                    association = candidate
                    readFocusScope?.retainAssociation(candidate)
                }
            }
        }
        if request.allowUINavigation, request.needsTracks, runtime.canPostEvents(),
           let mouse = runtime.observationMouseRuntime,
           case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime.logicRuntime) {
            if let candidate = stackNavigation ?? OwnedTrackStackObservationNavigation(window: window, logic: runtime.logicRuntime, mouse: mouse,
                expectedProject: navigationProject, requiresProjectReference: request.projectRef != nil,
                referenceIsCurrent: navigationReferenceIsCurrent),
               navigation.map({ CFEqual(candidate.window, $0.window)
                   && candidate.title.utf8.elementsEqual($0.title.utf8)
                   && candidate.document.utf8.elementsEqual($0.document.utf8) }) ?? true {
                var expansionCandidate = candidate
                var permitsExpansion = true
                // A possible stack exposure still needs its original pre-action
                // view baseline. Only the held-association-only path reuses rows.
                if association != nil, originalPresentation == nil {
                    originalPresentation = try readPresentationBaseline(stoppingWhen: stopBeforeAXRead ?? stop)
                }
                stackNavigation = candidate
                if candidate.hasPendingHiddenTrackViewExposure,
                   request.scope == .wholeProject,
                   Set(request.domains) == Set([.tracks, .hierarchy, .strips, .associations]),
                   let association, association.permitsRead(), await navigationReferenceIsCurrent(), !stop() {
                    // Hide View changes the physical header census, so the
                    // association cannot be discovered after exposure. Observe
                    // only the exact currently visible header/strip pairs now;
                    // publication remains deferred until Hide View, selection,
                    // focus, and the original rail have all been restored.
                    hiddenViewAssociationCaptureAttempted = true
                    hiddenViewAssociationPairs = await association.observe(
                        referenceIsCurrent: navigationReferenceIsCurrent,
                        stoppingWhen: stop, allHeldHeaders: true,
                        populationReadDuration: .zero)
                    // The selection challenge can renew Logic's focused AX
                    // object even after its exact inverse. Do not carry the
                    // pre-challenge Hide View authority across that boundary.
                    // Reacquire every focus, rail, menu and project witness, or
                    // refuse exposure without falling back to the stale owner.
                    permitsExpansion = false
                    if association.effects.reason == nil,
                       association.effects.navigationPerformed,
                       association.effects.restoration == "restored",
                       !hiddenViewAssociationPairs.isEmpty,
                       association.permitsRead(), await navigationReferenceIsCurrent(), !stop(),
                       let renewed = OwnedTrackStackObservationNavigation(
                            window: candidate.window, logic: runtime.logicRuntime, mouse: mouse,
                            expectedProject: navigationProject,
                            requiresProjectReference: request.projectRef != nil,
                            referenceIsCurrent: navigationReferenceIsCurrent),
                       renewed.hasPendingHiddenTrackViewExposure,
                       CFEqual(renewed.window, candidate.window),
                       renewed.title.utf8.elementsEqual(candidate.title.utf8),
                       renewed.document.utf8.elementsEqual(candidate.document.utf8),
                       navigation.map({ CFEqual(renewed.window, $0.window)
                           && renewed.title.utf8.elementsEqual($0.title.utf8)
                           && renewed.document.utf8.elementsEqual($0.document.utf8) }) ?? true {
                        expansionCandidate = renewed
                        stackNavigation = renewed
                        permitsExpansion = true
                    }
                }
                if permitsExpansion, request.nameAssociationsOnly, !candidate.hasPendingHiddenTrackViewExposure {
                    let rows = candidate.originalHeaders.compactMap { header -> SavedTrackRail.Row? in
                        guard case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(
                            from: header, runtime: runtime.logicRuntime.ax) else { return nil }
                        let state = AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.logicRuntime.ax)
                        return .init(name: name, isStackHeader: state.isStackHeader, collapsed: state.collapsed)
                    }
                    if rows.count == candidate.originalHeaders.count,
                       SavedTrackRail.read(document: candidate.document, window: candidate.window, ax: runtime.logicRuntime.ax,
                                           reader: fileReader, live: rows) != nil { permitsExpansion = false }
                }
                if permitsExpansion {
                    readFocusScope?.retain(expansionCandidate)
                    await expansionCandidate.expand(stoppingWhen: stop)
                }
            }
        }
        func mergedEffects(_ stack: SessionPopulationObservation.UIEffects, _ mixer: SessionPopulationObservation.UIEffects) -> SessionPopulationObservation.UIEffects {
            guard stack.navigationPerformed else { return mixer }
            guard mixer.navigationPerformed else { return stack }
            var effects = stack
            effects.attempted += mixer.attempted.filter { !effects.attempted.contains($0) }
            effects.changed += mixer.changed.filter { !effects.changed.contains($0) }
            if mixer.restoration != "restored" { effects.restoration = mixer.restoration }
            effects.reason = stack.reason ?? mixer.reason
            return effects
        }
        do {
            // Logic fills the slots of a strip when it first draws the strip (LB-204). Before any slot is read,
            // visit both ends of the Mixer once if a hidden strip shows no route.
            if request.allowUINavigation, request.domains.contains(.strips) || request.domains.contains(.routing),
               let target = association.map({ MixerDrawTarget($0) }) ?? MixerDrawTarget(runtime: runtime.logicRuntime) {
                Self.noteDraw(await Self.drawHiddenRoutes(target, runtime: runtime.logicRuntime,
                    referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop), in: &drawEffects)
            }
            if request.allowUINavigation, request.scope == .selection, let association {
                associationFocusPreparation = await association.prepareSelectedChildFocusForPopulation(
                    mouse: runtime.observationMouseRuntime,
                    canPostEvents: runtime.canPostEvents,
                    referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop)
            }
            var independentStripReadback = false
            var independentBoundary: StateCache.CaptureBoundary?
            var sharedAcquisitionPerformed = false
            var sharedPairs: [HeldSelectionAssociation.Pair] = []
            var sharedSelected: [AXMixerStripBinding.Binding]?
            let populationReadStarted = ContinuousClock.now
            var finishBookend: ((Bool) throws -> SessionPopulationObservation.FreshPopulation)?
            var firstReadDuration = Duration.zero
            let prepare: (Duration, @escaping (Bool) throws -> SessionPopulationObservation.FreshPopulation) -> Void = { duration, finish in
                firstReadDuration = duration; finishBookend = finish
            }
            let canPrepare = request.allowUINavigation && request.scope == .wholeProject
                && Set(request.domains) == Set([.tracks, .hierarchy, .strips, .associations])
                && association != nil && navigation != nil
                && stackNavigation?.effects.navigationPerformed != true && navigation?.effects.navigationPerformed != true
            var population: SessionPopulationObservation.FreshPopulation = try await readExposedSessionPopulation(
                request: request, fileReader: fileReader,
                exposure: stackNavigation?.effects.navigationPerformed == true ? stackNavigation?.exposure : nil,
                preparingBookend: canPrepare ? prepare : nil,
                stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop
            )
            if hiddenViewAssociationCaptureAttempted, let association {
                population.uiEffects = mergedEffects(population.uiEffects, association.effects)
                if association.effects.reason != nil
                    || !association.effects.navigationPerformed
                    || association.effects.restoration != "restored"
                    || hiddenViewAssociationPairs.isEmpty {
                    population.stable = false
                    population.uiEffects.reason = population.uiEffects.reason
                        ?? association.effects.reason ?? "association_capture_unavailable"
                }
            }
            if let finishBookend {
                if let association, let navigation,
                   population.hiddenTracksShown == true,
                   population.mixerPresentation?.mode == "all", population.mixerPresentation?.typeFilters.count == 8,
                   population.mixerPresentation?.typeFilters.values.allSatisfy({ $0 == true }) == true,
                   let tracks = population.tracks, !tracks.isEmpty, tracks.allSatisfy({ $0.isStackHeader == false }),
                   let strips = population.strips, !strips.isEmpty,
                   CFEqual(association.window, navigation.window),
                   association.document.utf8.elementsEqual(navigation.document.utf8),
                   population.project?.filePath == URL(string: association.document)?.path,
                   population.project?.name.utf8.elementsEqual(Self.projectName(fromWindowTitle: association.title).utf8) == true,
                   tracks.count == association.headers.count,
                   zip(tracks, association.headers).allSatisfy({ state, header in
                       guard let owner = state.physicalBinding else { return false }
                       return CFEqual(owner.window, association.window) && CFEqual(owner.header, header)
                           && owner.document.utf8.elementsEqual(association.document.utf8)
                   }), strips.count == association.strips.count,
                   zip(strips, association.strips).allSatisfy({ state, strip in
                       guard let owner = state.physicalBinding else { return false }
                       return CFEqual(owner.window, association.window) && CFEqual(owner.mixer, association.mixer)
                           && CFEqual(owner.strip, strip) && owner.document.utf8.elementsEqual(association.document.utf8)
                   }), association.permitsRead(), await navigationReferenceIsCurrent(), !stop() {
                    // This first sample is not accepted data. The same complete
                    // reader bookends the excursion before any rows are published.
                    sharedAcquisitionPerformed = true
                    sharedPairs = await association.observe(referenceIsCurrent: navigationReferenceIsCurrent,
                        stoppingWhen: stop, allHeldHeaders: true, challengePopulation: population,
                        populationReadDuration: firstReadDuration)
                    if association.effects.reason == nil {
                        sharedSelected = await navigation.observeWholeStripSelection(readFocusScope: readFocusScope,
                            stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                    }
                }
                if sharedAcquisitionPerformed, association?.effects.reason != nil {
                    independentBoundary = await associationReadbackBoundary()
                }
                population = try finishBookend(sharedAcquisitionPerformed)
            }
            if sharedAcquisitionPerformed {
                population.uiEffects = association?.effects ?? .init()
                if let effects = navigation?.effects, effects.navigationPerformed {
                    population.uiEffects = mergedEffects(population.uiEffects, effects)
                }
                if population.uiEffects.reason != nil || (population.uiEffects.navigationPerformed && population.uiEffects.restoration != "restored") {
                    independentStripReadback = population.stable && sharedPairs.isEmpty
                        && navigation?.effects.navigationPerformed != true
                        && association?.permitsIndependentStripReadback() == true
                    population.stable = independentStripReadback
                }
                if population.stable {
                    let pairs = sharedPairs.filter { pair in
                        population.tracks?.filter({ $0.physicalBinding?.matches(pair.track) == true }).count == 1
                            && population.strips?.filter({ $0.physicalBinding?.matches(pair.strip) == true }).count == 1
                    }
                    let selectedMatch = sharedSelected.map { selected in
                        population.strips?.count == selected.count
                            && zip(population.strips ?? [], selected).allSatisfy({ $0.physicalBinding?.matches($1) == true })
                    } ?? true
                    if pairs.count == sharedPairs.count, selectedMatch, association?.permitsRead() == true,
                       await navigationReferenceIsCurrent(), !stop() {
                        population.selectionAssociations = pairs
                        population.ownedMixerSelectedPopulation = sharedSelected
                        if independentStripReadback {
                            population.associationReadbackBoundary = independentBoundary
                        } else if !pairs.isEmpty {
                            population.associationReadbackBoundary = await associationReadbackBoundary()
                        }
                    } else { population.stable = false }
                }
            }
            let populationReadDuration = populationReadStarted.duration(to: .now)
            var associationDuration = Duration.zero
            if association != nil, originalPresentation == nil {
                // These fresh independent bookends precede every association
                // selection. Retain them instead of another full view discovery.
                originalPresentation = population
                reusesAssociationPresentation = true
            }
            let mixerNavigationPerformed = navigation?.effects.navigationPerformed == true
            let stackNavigationPerformed = stackNavigation?.effects.navigationPerformed == true
            var associationCapturedAfterStackExposure = false
            var exposedHeaderFocus: OwnedTrackStackObservationNavigation.ReadFocusScope.PassiveHeaderReadFocus?
            if association == nil, request.allowUINavigation, request.domains.contains(.associations),
               population.stable, stackNavigationPerformed, !mixerNavigationPerformed,
               let stack = stackNavigation, stack.effects.reason == nil,
               !stack.capturedDisclosureExposures(in: population.tracks).isEmpty,
               stack.permitsHeldPassiveHeaderFocus(),
               let heldFocus = OwnedTrackStackObservationNavigation.ReadFocusScope.PassiveHeaderReadFocus(
                    window: stack.window, logic: runtime.logicRuntime),
               CFEqual(heldFocus.focus, stack.originalFocus),
               let candidate = HeldSelectionAssociation(window: stack.window, logic: runtime.logicRuntime,
                    expectedProject: navigationProject, requiresProjectReference: request.projectRef != nil,
                    allowsSelectedChildRailEntry: true, retainedHeaderFocus: heldFocus,
                    retainedTrackBindings: population.tracks?.compactMap(\.physicalBinding)),
               let tracks = population.tracks, tracks.count == candidate.headers.count,
               zip(tracks, candidate.headers).allSatisfy({ row, header in
                    row.physicalBinding.map { CFEqual($0.window, candidate.window) && CFEqual($0.header, header)
                        && $0.document.utf8.elementsEqual(candidate.document.utf8) } == true
               }), let strips = population.strips, strips.count == candidate.strips.count,
               zip(strips, candidate.strips).allSatisfy({ row, strip in
                    row.physicalBinding.map { CFEqual($0.window, candidate.window) && CFEqual($0.mixer, candidate.mixer)
                        && CFEqual($0.strip, strip) && $0.document.utf8.elementsEqual(candidate.document.utf8) } == true
               }), candidate.permitsRead(), await navigationReferenceIsCurrent(), !stop() {
                // The collapsed baseline could not hold descendants. Acquire
                // only their actual exposed CFs, never a name/count/index join.
                association = candidate
                associationCapturedAfterStackExposure = true
                exposedHeaderFocus = heldFocus
                readFocusScope?.retainAssociation(candidate)
            }
            func collectRouting(_ original: SessionPopulationObservation.FreshPopulation) async throws -> SessionPopulationObservation.FreshPopulation {
                var population = original
                guard request.allowUINavigation, request.domains.contains(.routing), population.stable,
                      !stackNavigationPerformed, !mixerNavigationPerformed else { return population }
                // Retain the actual pre-popup restoration duty. Cancel may expose
                // a transient new-strip layout before the existing renewal settles.
                let inputRestorationGeometry = association?.observedMixerViewportGeometry()
                var checked: [SessionPopulationObservation.HeldCheckedOutput] = []
                var checkedInputs: [SessionPopulationObservation.HeldCheckedInput] = []
                var formats: [RoutingFormat] = []
                var renewals: [OriginalHeaderSourceRenewal] = []
                var renewedSlots: [AXMixerInputSlotBinding] = []
                // Only the selected capture's actual association may supply
                // fresh popup membership without rediscovery.
                var routingReadScope = request.scope == .selection ? association : nil
                let focusedOriginalHeaderBaseline = association?.originalHeaderFocusBaseline(
                    observedPairs: population.selectionAssociations)
                let rows = population.strips ?? []
                // A whole-project read follows its strips over the redraws that its own menus cause.
                let census = request.scope == .wholeProject ? association.flatMap { RoutingCensus($0, rows: rows) } : nil
                let selectedRow = census?.selectedRow()
                let menusStarted = ContinuousClock.now
                var checkedRows: [Int] = [], uncheckedMenus = 0
                var inputProofs: [(row: Int, slot: AXMixerInputSlotBinding, byHeader: Bool)] = []
                var formatRows: [(row: Int, value: String)] = []
                if census != nil {
                    formatRows = rows.enumerated().compactMap { row, strip in
                        strip.physicalBinding.flatMap { RoutingFormat($0, runtime: runtime.logicRuntime.ax) }
                            .map { (row: row, value: $0.value) }
                    }
                }
                func renewCensus(_ census: RoutingCensus) -> Bool {
                    let current = census.renew(observingScope: { readFocusScope?.retainAssociation($0) })
                    routingScope = census.scope
                    return current
                }
                // The menus of buses, sends and the selected strip come first, the others while time is left.
                // A bus input whose strip has a header comes last: only the renewal by that header keeps it, and
                // the next input menu could retire the renewed strip again.
                func hasHeaderedBusInput(_ row: Int) -> Bool {
                    guard census != nil, let owner = rows[row].physicalBinding,
                          rows[row].input.map({ RoutingGraphPublication.classifyOutputLabel($0).0 == .bus }) == true else { return false }
                    return population.selectionAssociations.filter { $0.strip.matches(owner) }.count == 1
                }
                let headered = rows.indices.filter { hasHeaderedBusInput($0) }
                let others = rows.indices.filter { !headered.contains($0) }
                var jobs = others.map { (row: $0, optional: false) }
                if census != nil {
                    jobs += others.map { (row: $0, optional: true) }
                    jobs += headered.map { (row: $0, optional: false) }
                }
                stripReads: for job in jobs {
                    let strip = rows[job.row]
                    guard !stop(), await navigationReferenceIsCurrent() else {
                        try SessionPopulationObservation.requireOwnedAcquisition()
                        throw SessionPopulationObservation.AcquisitionError.ownershipLost
                    }
                    // The graph still publishes only checked bus edges. Acquire supported
                    // non-bus before-assignments too; the display label selects a reader,
                    // never supplies assignment, source or destination identity.
                    var candidates: [(input: Bool, ordinal: Int?, nonBusInput: Bool)] = []
                    if let slot = strip.inputSlotBinding, let owner = strip.physicalBinding,
                       slot.owner.matches(owner),
                       let observed = strip.inputObservation, observed.state == .observedSource,
                       let label = observed.source, label.utf8.elementsEqual(slot.source.utf8),
                       InputAssignment.classifiedMenuTitle(label) != nil
                        || AXLocalePolicy.unassignedInputSlotLabel.matches(label, mode: .exact) {
                        candidates.append((true, nil, RoutingGraphPublication.classifyOutputLabel(label).0 != .bus))
                    }
                    if let label = strip.output, OutputAssignment.observed(slotLabel: label) != nil {
                        candidates.append((false, nil, false))
                    }
                    let slots = strip.sendSlots ?? []
                    for slot in slots where slot.state == .occupiedUnknownDestination && slot.ordinal >= 0 {
                        if slots.filter({ $0.ordinal == slot.ordinal }).count == 1 {
                            candidates.append((false, slot.ordinal, false))
                        }
                    }
                    if census != nil {
                        let outputNamesBus = strip.output.map { RoutingGraphPublication.classifyOutputLabel($0).0 == .bus } == true
                        candidates = candidates.filter { candidate in
                            let first = headered.contains(job.row) || (candidate.input ? !candidate.nonBusInput
                                : candidate.ordinal != nil || outputNamesBus || job.row == selectedRow)
                            return first != job.optional
                        }
                        if job.optional, menusStarted.duration(to: .now) > Self.optionalRoutingMenuBudget {
                            uncheckedMenus += candidates.count
                            continue
                        }
                    }
                    guard !candidates.isEmpty else { continue }
                    guard let originalOwner = strip.physicalBinding,
                          population.strips?.filter({ $0.physicalBinding?.matches(originalOwner) == true }).count == 1 else { continue }
                    let pairs = population.selectionAssociations.filter { $0.strip.matches(originalOwner) }
                    if census == nil, request.scope != .selection || pairs.count == 1,
                       let format = RoutingFormat(originalOwner, runtime: runtime.logicRuntime.ax) {
                        formats.append(format)
                    }
                    var heldOwner = originalOwner
                    var heldPair = pairs.count == 1 && population.selectionAssociations.filter { candidatePair in
                        pairs.first.map { candidatePair.track.matches($0.track) } ?? false
                    }.count == 1 ? pairs.first : nil
                    var waiting = candidates, tries = 0
                    while let candidate = waiting.first {
                        var again = false
                        defer { if again { tries += 1 } else { waiting.removeFirst(); tries = 0 } }
                        guard !stop(), await navigationReferenceIsCurrent() else {
                            try SessionPopulationObservation.requireOwnedAcquisition()
                            throw SessionPopulationObservation.AcquisitionError.ownershipLost
                        }
                        if let census {
                            func slotReads() -> Bool {
                                let strip = census.owners[job.row].strip, ax = runtime.logicRuntime.ax
                                if let ordinal = candidate.ordinal {
                                    return AXLogicProElements.assignedSendMenuControl(in: strip, ordinal: ordinal, runtime: ax) != nil
                                }
                                return candidate.input
                                    ? AXLogicProElements.inputSlotReading(in: strip, runtime: ax) == .source(rows[job.row].input ?? "")
                                    : AXLogicProElements.outputSlotReading(in: strip, runtime: ax) == .destination(rows[job.row].output ?? "")
                            }
                            var ready = renewCensus(census)
                            if ready, !slotReads() {
                                // An earlier menu made Logic replace this strip outside the view.
                                if !job.optional {
                                    Self.noteDraw(await Self.drawHiddenRoutes(.init(census.scope), runtime: runtime.logicRuntime,
                                        referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop), in: &drawEffects)
                                }
                                ready = !job.optional && renewCensus(census) && slotReads()
                            }
                            guard ready else {
                                uncheckedMenus += 1
                                Log.info("Routing menu not opened: strip=\(job.row) input=\(candidate.input) send=\(candidate.ordinal ?? -1), strip not current or its slot unread", subsystem: "ax")
                                continue
                            }
                            heldOwner = census.owners[job.row]
                        }
                        let owner = heldOwner
                        // A strip with a header keeps the renewal by that header as its input's authority. A strip
                        // without one is followed by its place.
                        let pair: HeldSelectionAssociation.Pair? = census == nil ? heldPair : heldPair.map {
                            HeldSelectionAssociation.Pair(track: $0.track, strip: owner, source: $0.source)
                        }
                        let ownerFocusBaseline = focusedOriginalHeaderBaseline.flatMap {
                            CFEqual($0.focus, owner.strip) ? $0 : nil
                        }
                        // Renewal of one All-view input needs that original pair
                        // and its inverse. The population walk already collected
                        // peers. Repeating discovery per popup can exhaust the lease.
                        let capturedPeerHeaders: [AXTrackBinding.Binding]?
                        if request.scope == .selection, pair != nil {
                            capturedPeerHeaders = population.selectionAssociations.map(\.track)
                        } else if population.mixerPresentation?.mode == "all", let pair {
                            capturedPeerHeaders = [pair.track]
                        } else { capturedPeerHeaders = nil }
                        if census == nil, request.domains.contains(.associations), pair == nil {
                            if request.scope == .selection { continue }
                            // A Mixer-only Aux has no Arrange header. Read its held input
                            // directly, with no header renewal or positional fallback.
                            if candidate.input {
                                guard let type = strip.typeLabelBinding, type.owner.matches(owner),
                                      let label = strip.typeLabelObservation, label.observesAux,
                                      type.label.utf8.elementsEqual(label.label.utf8) else { continue }
                            }
                        }
                        // Neutral output acquisition is limited to this capture's
                        // actual unique header/source pair, including whole-project
                        // requests. A No Output caption grants no recovery custody.
                        if !candidate.input, candidate.ordinal == nil, pair == nil,
                           strip.output.flatMap(OutputAssignment.observed(slotLabel:)) == .noOutput { continue }
                        let readingScope = candidate.input && pair != nil ? routingReadScope : census?.scope ?? routingReadScope
                        let menuStarted = ContinuousClock.now
                        let renewedFocus: @Sendable (HeldSelectionAssociation) -> Void = { held in
                            held.nominateRoutingCandidates(from: original)
                            readFocusScope?.retainAssociation(held)
                        }
                        let read = await AXMixerStripBinding.$current.withValue(owner) {
                            if candidate.input {
                                return await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                                    if candidate.nonBusInput {
                                        return await Self.getCheckedInputObservation(runtime: runtime.logicRuntime,
                                            restoringMixerGeometry: inputRestorationGeometry,
                                            observingPopupFocus: { readFocusScope?.retainRoutingPopupFocus($0) },
                                            observingRenewedFocus: renewedFocus,
                                            observingPeerHeaders: capturedPeerHeaders,
                                            readingOriginalScope: readingScope,
                                            recoveringRetiredFocusFrom: ownerFocusBaseline)
                                    }
                                    return await Self.getInputBusObservation(runtime: runtime.logicRuntime,
                                        restoringMixerGeometry: inputRestorationGeometry,
                                        observingPopupFocus: { readFocusScope?.retainRoutingPopupFocus($0) },
                                        observingRenewedFocus: renewedFocus,
                                        observingPeerHeaders: capturedPeerHeaders,
                                        readingOriginalScope: readingScope,
                                        recoveringRetiredFocusFrom: ownerFocusBaseline)
                                }
                            }
                            return await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                                await Self.getOutputObservation(runtime: runtime.logicRuntime, sendOrdinal: candidate.ordinal,
                                    observingSendMode: candidate.ordinal != nil,
                                    requiringSendMode: false,
                                    readingOriginalScope: readingScope,
                                    observingPopupFocus: { readFocusScope?.retainRoutingPopupFocus($0) })
                            }
                        }
                        let receipt = read.result.message.data(using: .utf8).flatMap {
                            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                        }
                        if receipt?["navigation_attempted"] as? Bool == true {
                            population.uiEffects.navigationPerformed = true
                            if !population.uiEffects.attempted.contains("routing_popup") {
                                population.uiEffects.attempted.append("routing_popup")
                            }
                            if receipt?["popup_menu_state"] as? String == "closed"
                                || receipt?["menu_custody_at_read"] as? Bool == true {
                                if !population.uiEffects.changed.contains("routing_popup") {
                                    population.uiEffects.changed.append("routing_popup")
                                }
                            }
                            // A retired focus cannot be CF-equal to its replacement.
                            // Only the actual original selected header/focused-strip
                            // pair and its verified selection inverse can qualify it.
                            let renewedOriginalFocus = read.inputRenewal.map { renewal in
                                guard let association else { return false }
                                return renewal.restoresOriginalFocus(of: association, source: owner,
                                    runtime: runtime.logicRuntime)
                            } ?? false
                            let restored = receipt?["popup_menu_state"] as? String == "closed"
                                && (receipt?["focus_restoration"] as? String == "restored" || renewedOriginalFocus)
                            population.uiEffects.restoration = restored ? "restored" : "partially_restored"
                            if let renewalEffects = read.renewalEffects {
                                // The popup may have closed before a later owned
                                // selection failed to return. Preserve that actual
                                // duty even when no checked input can be retained.
                                population.uiEffects = mergedEffects(population.uiEffects, renewalEffects)
                            }
                            routingEffects = population.uiEffects
                            if population.uiEffects.restoration != "restored" {
                                population.stable = false
                                population.uiEffects.reason = population.uiEffects.reason ?? "routing_popup_not_restored"
                                break stripReads
                            }
                        }
                        if census != nil {
                            let took = menuStarted.duration(to: .now).components
                            Log.info("Routing menu: strip=\(job.row) input=\(candidate.input) send=\(candidate.ordinal ?? -1) paired=\(pair != nil) ms=\(took.seconds * 1000 + took.attoseconds / 1_000_000_000_000_000)", subsystem: "ax")
                        }
                        if let census, candidate.input ? read.inputSlot == nil : read.assignment == nil {
                            let why = ["error", "hint", "acquisition_checkpoint", "what_was_observed"]
                                .compactMap { key in receipt?[key].map { "\(key)=\($0)" } }.joined(separator: ", ")
                            Log.info("Routing menu not read: strip=\(job.row) input=\(candidate.input) send=\(candidate.ordinal ?? -1), \(why)", subsystem: "ax")
                            // The menu before made Logic draw the strips anew, up to 0.6 s later (LB-209), and that took
                            // this strip away from its open menu. Nothing was chosen: read the new strip once more.
                            if tries == 0, !job.optional, !stop() {
                                again = true
                                var seen: AXUIElement?
                                for _ in 0..<5 {
                                    try? await Task.sleep(for: .milliseconds(200))
                                    guard renewCensus(census) else { continue }
                                    let now = census.owners[job.row].strip
                                    if let seen, CFEqual(seen, now) { break }
                                    seen = now
                                }
                                continue
                            }
                            uncheckedMenus += 1
                        }
                        if candidate.input {
                            let input = read.inputAssignment ?? read.assignment.flatMap { assignment -> InputAssignment? in
                                guard case .bus(let number) = assignment,
                                      OutputAssignment.busNumbers.contains(number) else { return nil }
                                return .bus(number)
                            }
                            if let census {
                                guard let input, let slot = read.inputSlot else { continue }
                                if let renewal = read.inputRenewal {
                                    guard census.adopt(renewal.observation) else { uncheckedMenus += 1; continue }
                                    routingScope = census.scope
                                    renewals.append(renewal)
                                    population.uiEffects = mergedEffects(population.uiEffects, renewal.observation.effects)
                                }
                                checkedInputs.append(.init(receiver: read.inputRenewal?.pair.strip ?? owner, assignment: input))
                                inputProofs.append((row: job.row, slot: slot, byHeader: pair != nil))
                            } else if let input {
                                if let renewal = read.inputRenewal, let slot = read.inputSlot {
                                    if routingReadScope != nil { routingReadScope = renewal.observation }
                                    renewals.append(renewal)
                                    renewedSlots.append(slot)
                                    checkedInputs.append(.init(receiver: renewal.pair.strip, assignment: input))
                                    // Later destinations are independently read from this
                                    // actually renewed source, never the retired owner.
                                    // Earlier checked facts retain their own CF witnesses.
                                    heldOwner = renewal.pair.strip
                                    heldPair = renewal.pair
                                    population.uiEffects = mergedEffects(population.uiEffects, renewal.observation.effects)
                                } else if let slot = read.inputSlot, slot.owner.matches(owner) {
                                    checkedInputs.append(.init(receiver: owner, assignment: input))
                                    renewedSlots.append(slot)
                                }
                            }
                        } else if let assignment = read.assignment {
                            checkedRows.append(job.row)
                            checked.append(.init(source: owner, assignment: assignment, sendOrdinal: candidate.ordinal,
                                sendNonRoutingChecks: read.sendNonRoutingChecks, sendMode: read.sendMode,
                                observedBusNumbers: read.observedBusNumbers, allocationCandidates: read.allocationCandidates,
                                sendControl: read.sendControl))
                        }
                    }
                }
                if let census {
                    population.uncheckedRoutingMenus = uncheckedMenus
                    guard population.stable, population.uiEffects.attempted.contains("routing_popup") else { return population }
                    var held = renewCensus(census)
                    if held, Self.routesFaded(since: rows, strips: census.owners.map(\.strip), in: census.scope.mixer,
                                              runtime: runtime.logicRuntime.ax) {
                        Self.noteDraw(await Self.drawHiddenRoutes(.init(census.scope), runtime: runtime.logicRuntime,
                            referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop), in: &drawEffects)
                        held = renewCensus(census)
                    }
                    let boundary = await associationReadbackBoundary()
                    let current = try await readExposedSessionPopulation(request: request, fileReader: fileReader,
                        stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                    let now = current.strips ?? []
                    let owners = now.compactMap(\.physicalBinding)
                    // The read can itself meet a redraw. It is then followed once more, or refused.
                    held = held && renewCensus(census) && owners.count == now.count && owners.count == census.owners.count
                        && zip(owners, census.owners).allSatisfy { $0.matches($1) }
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                    let before = try? encoder.encode(rows)
                    let valuesAgree = before != nil && before == (try? encoder.encode(now))
                    // An input proved through its header stays with exactly that strip and control. Only our own
                    // next input menu may have retired the strip: two receivers of one bus both have a header, and
                    // each menu draws the other strip again. That fact then follows its place, for a name no other
                    // strip has and with every value as captured. Retired by anything else, it is dropped and counted.
                    func staysPut(_ i: Int) -> Bool { owners[inputProofs[i].row].matches(checkedInputs[i].receiver) }
                    let kept = held ? checkedInputs.indices.filter { i in
                        let name = rows[inputProofs[i].row].name
                        return !inputProofs[i].byHeader || staysPut(i)
                            || (i < checkedInputs.count - 1 && name != nil && rows.filter { $0.name == name }.count == 1)
                    } : []
                    let slotsAgree = kept.allSatisfy {
                        !inputProofs[$0].byHeader || !staysPut($0)
                            || now[inputProofs[$0].row].inputSlotBinding?.matches(inputProofs[$0].slot) == true
                    }
                    let surviving = renewals.filter { renewal in owners.contains { $0.matches(renewal.pair.strip) } }
                    guard current.stable, held, valuesAgree, slotsAgree,
                          surviving.allSatisfy({ $0.permits(runtime: runtime.logicRuntime) }), current.project?.filePath == population.project?.filePath,
                          await navigationReferenceIsCurrent(), !stop() else {
                        Log.info("Routing population refused: stable=\(current.stable),strips=\(held),values=\(valuesAgree),slots=\(slotsAgree),rows=\(rows.count)/\(now.count),fields=\(Self.changedStripFields(rows, now))", subsystem: "ax")
                        population.stable = false
                        population.uiEffects.reason = "routing_population_moved"
                        return population
                    }
                    let ax = runtime.logicRuntime.ax
                    var restored = current
                    restored.uiEffects = population.uiEffects
                    restored.uncheckedRoutingMenus = uncheckedMenus + checkedInputs.count - kept.count
                    // Any other fact stays with the strip at its place: names, order and every value are as captured.
                    restored.checkedInputs = kept.map {
                        .init(receiver: owners[inputProofs[$0].row], assignment: checkedInputs[$0].assignment)
                    }
                    restored.checkedOutputs = zip(checked, checkedRows).map { fact, row in
                        .init(source: owners[row], assignment: fact.assignment, sendOrdinal: fact.sendOrdinal,
                              sendNonRoutingChecks: fact.sendNonRoutingChecks, sendMode: fact.sendMode,
                              observedBusNumbers: fact.observedBusNumbers, allocationCandidates: fact.allocationCandidates,
                              sendControl: fact.sendControl.flatMap {
                                  AXLogicProElements.assignedSendMenuControl(in: owners[row].strip, ordinal: $0.ordinal, runtime: ax)
                              })
                    }
                    restored.routingFormats = formatRows.compactMap { entry in
                        RoutingFormat(owners[entry.row], runtime: ax).flatMap { $0.value == entry.value ? $0 : nil }
                    }
                    restored.selectionAssociations = population.selectionAssociations.compactMap { pair in
                        // A track keeps its strip only while that strip lives or its header named the new one.
                        let candidate = renewals.last { $0.originalTrack.matches(pair.track) }?.pair ?? pair
                        return owners.filter { $0.matches(candidate.strip) }.count == 1 ? candidate : nil
                    }
                    routingPresentationRenewal = surviving.count == 1 ? surviving.first : nil
                    restored.associationReadbackBoundary = boundary
                    return restored
                }
                if population.stable, !checked.isEmpty || !checkedInputs.isEmpty {
                    // The menus above can have made Logic draw the strips anew: one outside the view then shows no
                    // route any more, and the reading below would take that for a change (LB-204).
                    if request.allowUINavigation, let target = MixerDrawTarget(runtime: runtime.logicRuntime),
                       let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(
                           in: target.mixer, runtime: runtime.logicRuntime.ax)?.strips,
                       Self.routesFaded(since: population.strips ?? [], strips: strips, in: target.mixer, runtime: runtime.logicRuntime.ax) {
                        Self.noteDraw(await Self.drawHiddenRoutes(target, runtime: runtime.logicRuntime,
                            referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop), in: &drawEffects)
                    }
                    let boundary = renewals.isEmpty
                        ? population.associationReadbackBoundary : await associationReadbackBoundary()
                    var current = try await readExposedSessionPopulation(request: request, fileReader: fileReader,
                        stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                    let originalValues = try? encoder.encode(population.strips)
                    var valuesAgree = originalValues != nil && originalValues == (try? encoder.encode(current.strips))
                    let protectedPeers = population.selectionAssociations.map(\.strip)
                        + renewals.flatMap { [$0.original, $0.pair.strip] }
                        + checked.map(\.source) + checkedInputs.map(\.receiver)
                    if !valuesAgree, current.stable,
                       request.scope == .selection, request.domains.contains(.associations),
                       let before = population.strips, let after = current.strips,
                       Self.onlyPeerDisplaysBecameReadable(before: before, after: after, protecting: protectedPeers) {
                        // The earlier unreadable display proved no preserved value.
                        // Corroborate the new raw rows once, without another popup
                        // or setter; every known field and protected row stayed exact.
                        let corroborated = try await readExposedSessionPopulation(request: request, fileReader: fileReader,
                            stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                        let oldRows = current.strips ?? [], newRows = corroborated.strips ?? []
                        let sameOwnersAndSlots = oldRows.count == newRows.count && zip(oldRows, newRows).allSatisfy { old, new in
                            guard let owner = old.physicalBinding, new.physicalBinding?.matches(owner) == true else { return false }
                            switch (old.inputSlotBinding, new.inputSlotBinding) {
                            case (nil, nil): return true
                            case (.some(let a), .some(let b)): return a.matches(b)
                            default: return false
                            }
                        }
                        if corroborated.stable, sameOwnersAndSlots,
                           let currentValues = try? encoder.encode(current.strips),
                           let corroboratedValues = try? encoder.encode(corroborated.strips),
                           currentValues == corroboratedValues,
                           current.project?.filePath == corroborated.project?.filePath {
                            current = corroborated
                            valuesAgree = true
                        }
                    }
                    let rows = current.strips ?? []
                    let survivingRenewals = renewals.filter { renewal in
                        rows.filter { $0.physicalBinding?.matches(renewal.pair.strip) == true }.count == 1
                    }
                    let ownersAgree: Bool
                    if survivingRenewals.count == 1, let renewal = survivingRenewals.first,
                       renewals.last?.pair.strip.matches(renewal.pair.strip) == true {
                        // Cancel may retire the entire physical census. These are
                        // new raw rows, not old identities mapped by label/index.
                        // Bookend their exact ordered ownership against the full
                        // census held by the actual renewed selection/inverse.
                        ownersAgree = population.strips?.count == current.strips?.count
                            && rows.count == renewal.observation.strips.count
                            && zip(rows, renewal.observation.strips).allSatisfy { row, strip in
                                guard let owner = row.physicalBinding else { return false }
                                return owner.matches(.init(window: renewal.pair.strip.window,
                                    mixer: renewal.pair.strip.mixer, strip: strip,
                                    document: renewal.pair.strip.document))
                            }
                    } else {
                        ownersAgree = population.strips?.count == current.strips?.count
                            && zip(population.strips ?? [], current.strips ?? []).allSatisfy { old, new in
                                guard let owner = old.physicalBinding else { return new.physicalBinding == nil }
                                return new.physicalBinding?.matches(owner) == true
                            }
                    }
                    let slotsAgree = renewedSlots.allSatisfy { slot in
                        if rows.contains(where: { $0.physicalBinding?.matches(slot.owner) == true }) {
                            return rows.filter { $0.inputSlotBinding?.matches(slot) == true }.count == 1
                        }
                        // A later owned acquisition can retire an earlier checked
                        // receiver again. Discard that fact, never transfer it to
                        // the new row; a still-current owner's changed slot refuses.
                        return renewals.contains { $0.pair.strip.matches(slot.owner) }
                    }
                    let survivingFormats = formats.filter { format in
                        !stop() && current.strips?.filter { $0.physicalBinding?.matches(format.owner) == true }.count == 1
                            && format.stillMatches(runtime: runtime.logicRuntime.ax)
                    }
                    if current.stable, valuesAgree, ownersAgree, slotsAgree,
                       survivingRenewals.allSatisfy({ $0.permits(runtime: runtime.logicRuntime) }),
                       current.project?.filePath == population.project?.filePath,
                       await navigationReferenceIsCurrent(), !stop() {
                        var restored = current
                        restored.uiEffects = population.uiEffects
                        restored.routingFormats = survivingFormats
                        restored.checkedOutputs = checked.filter { reading in
                            current.strips?.filter { $0.physicalBinding?.matches(reading.source) == true }.count == 1
                        }
                        restored.checkedInputs = checkedInputs.filter { reading in
                            current.strips?.filter { $0.physicalBinding?.matches(reading.receiver) == true }.count == 1
                        }
                        restored.selectionAssociations = population.selectionAssociations.compactMap { pair in
                            let candidate = renewals.first {
                                $0.original.matches(pair.strip) && $0.originalTrack.matches(pair.track)
                            }?.pair ?? pair
                            // Unrelated retired pairs are discarded, never rebound.
                            return current.strips?.filter { $0.physicalBinding?.matches(candidate.strip) == true }.count == 1
                                ? candidate : nil
                        }
                        restored.associationReadbackBoundary = boundary
                        routingPresentationRenewal = survivingRenewals.count == 1 ? survivingRenewals.first : nil
                        population = restored
                    } else {
                        // Structural diagnostics only: no extra host read, value/name
                        // disclosure, replacement authority or acceptance relaxation.
                        var changedFields: [String] = []
                        if !valuesAgree {
                            for (index, pair) in zip(population.strips ?? [], rows).enumerated() {
                                guard changedFields.count < 4,
                                      let oldData = try? encoder.encode(pair.0), let newData = try? encoder.encode(pair.1),
                                      oldData != newData,
                                      let old = try? JSONSerialization.jsonObject(with: oldData) as? [String: Any],
                                      let new = try? JSONSerialization.jsonObject(with: newData) as? [String: Any] else { continue }
                                let keys = Set(old.keys).union(new.keys).filter {
                                    (old[$0] as? NSObject)?.isEqual(new[$0]) != true
                                }.sorted().map { key in
                                    let shown = [old, new].map { $0[key] == nil ? "none" : ($0[key] as? String).map(Self.isGenericSlotCaption) == true ? "generic" : "read" }
                                    return "\(key)(\(shown[0])>\(shown[1]))"
                                }
                                changedFields.append("\(index):\(keys.joined(separator: ","))")
                            }
                        }
                        Log.info("Routing population refused: stable=\(current.stable),values=\(valuesAgree),owners=\(ownersAgree),slots=\(slotsAgree),rows=\(population.strips?.count ?? -1)/\(rows.count),renewals=\(renewals.count)/\(survivingRenewals.count),fields=\(changedFields.joined(separator: ";"))", subsystem: "ax")
                        population.stable = false
                        population.uiEffects.reason = "routing_population_moved"
                    }
                }
                return population
            }
            if !sharedAcquisitionPerformed, let association, associationFocusPreparation != false,
               !stackNavigationPerformed || associationCapturedAfterStackExposure,
               navigation?.effects.reason == nil, population.stable,
               association.effects.reason == nil {
                let associationStart = ContinuousClock.now
                if request.scope == .wholeProject, !stackNavigationPerformed, !mixerNavigationPerformed,
                   request.nameAssociationsOnly || Set(request.domains).subtracting([.routing]) == Set([.tracks, .strips, .associations]),
                   !stop(), await navigationReferenceIsCurrent(), let pairs = association.orderedPairs(population, allowingStacks: request.nameAssociationsOnly),
                   await navigationReferenceIsCurrent(), !stop() {
                    population.selectionAssociations = pairs
                } else if request.inspectionReport, !request.allowUINavigation || request.scope == .wholeProject,
                          !stop(), await navigationReferenceIsCurrent(),
                          let anchors = association.reportPairs(population, navigating: request.allowUINavigation, anchorsOnly: true),
                          await navigationReferenceIsCurrent(), !stop() {
                    if request.allowUINavigation && anchors.count < (population.tracks?.count ?? 0) {
                        population.selectionAssociations = await association.completeReport(population, passive: anchors,
                            referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop,
                            populationReadDuration: populationReadDuration)
                    } else { population.selectionAssociations = anchors }
                } else if request.allowUINavigation {
                    population.selectionAssociations = await association.observe(
                        referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop,
                        allHeldHeaders: request.scope == .wholeProject,
                        narrowChallengeHeaders: (population.tracks ?? []).filter { $0.isStackHeader == false }
                            .compactMap(\.physicalBinding),
                        challengePopulation: population,
                        populationReadDuration: populationReadDuration)
                }
                associationDuration = associationStart.duration(to: .now)
                population.uiEffects = association.effects
                if association.effects.reason != nil {
                    // A failed optional probe or scroll inverse supplies no
                    // associations. Only an unchanged, independently re-read
                    // All population can still supply physical strip refs.
                    independentStripReadback = request.scope == .wholeProject
                        && population.mixerPresentation?.mode == "all"
                        && !stackNavigationPerformed && !mixerNavigationPerformed
                        && association.permitsIndependentStripReadback()
                    population.stable = independentStripReadback
                    population.selectionAssociations = []
                }
                // Reacquire after navigation before publishing any physical reference.
                if association.effects.navigationPerformed, population.stable {
                    let boundary = independentStripReadback
                        || (association.effects.restoration == "restored" && association.effects.reason == nil)
                        ? await associationReadbackBoundary() : nil
                    let current = try? await readExposedSessionPopulation(request: request, fileReader: fileReader,
                        exposure: associationCapturedAfterStackExposure ? stackNavigation?.exposure : nil,
                        stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                    func sameValues<T: Encodable>(_ lhs: T?, _ rhs: T?) -> Bool {
                        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                        guard let a = try? encoder.encode(lhs), let b = try? encoder.encode(rhs) else { return false }
                        return a == b
                    }
                    func difference() -> String? {
                        guard let current, current.stable else { return "restored_read" }
                        if association.hasPassiveMixerGroup || population.mixerPresentation?.mode == "all" {
                            if let field = association.restoredIdentityDifference(population, current) { return field }
                            if association.hasPassiveMixerGroup && !independentStripReadback { return nil }
                        }
                        guard sameValues(population.project, current.project) else { return "project" }
                        guard sameValues(population.tracks, current.tracks) else { return "track_values" }
                        guard population.tracks?.map(\.selectionReadback) == current.tracks?.map(\.selectionReadback)
                        else { return "track_selection" }
                        guard population.tracks?.map(\.hideButtonReadback) == current.tracks?.map(\.hideButtonReadback)
                        else { return "track_hide" }
                        return sameValues(population.strips, current.strips) ? nil : "strip_values"
                    }
                    if let field = difference() {
                        Log.info("Association population refused: field=\(field)", subsystem: "ax")
                        population.selectionAssociations = []
                        population.stable = false
                        population.uiEffects.reason = "association_population_moved"
                    } else if population.stable, association.permitsRead(),
                              !independentStripReadback || association.permitsIndependentStripReadback(),
                              await navigationReferenceIsCurrent(), !stop(),
                              var restoredPopulation = current {
                        // Return the new native rows, not the earlier observation
                        // accepted against a later cache boundary. All physical
                        // owners must still be the original held objects.
                        restoredPopulation.selectionAssociations = population.selectionAssociations
                        restoredPopulation.uiEffects = population.uiEffects
                        restoredPopulation.associationReadbackBoundary = boundary
                        population = restoredPopulation
                    } else {
                        population.selectionAssociations = []
                        population.stable = false
                        population.uiEffects.reason = population.uiEffects.reason ?? "association_population_moved"
                    }
                }
            }
            if associationFocusPreparation == true, let association {
                let restored = await association.restorePreparedPopulationFocus(
                    referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop)
                let populationReason = population.uiEffects.reason
                population.uiEffects = mergedEffects(population.uiEffects, association.effects)
                if restored { population.uiEffects.restoration = association.effects.restoration }
                population.uiEffects.reason = populationReason ?? association.effects.reason
                if !restored { population.stable = false }
                else if population.stable, !population.selectionAssociations.isEmpty,
                        association.effects.reason == nil {
                    let restoredPresentation = try? readPresentationBaseline(
                        stoppingWhen: stopBeforeAXRead ?? stop)
                    let renewedPresentation: SessionPopulationObservation.FreshPopulation? = {
                        guard population.selectionAssociations.count == 1,
                              let pair = population.selectionAssociations.first,
                              let previousObservation = population.presentationObservation,
                              let currentObservation = restoredPresentation?.presentationObservation,
                              previousObservation.matchesViewTransport(currentObservation),
                              let previousBinding = population.presentationBinding,
                              let currentBinding = restoredPresentation?.presentationBinding,
                              previousBinding.matches(currentBinding,
                                restoredPreparedFocusOf: association, source: pair.strip)
                        else { return nil }
                        return restoredPresentation
                    }()
                    let boundary = await associationReadbackBoundary()
                    if association.permitsRead(), await navigationReferenceIsCurrent(), !stop() {
                        population.associationReadbackBoundary = boundary
                        if let renewedPresentation,
                           let currentObservation = renewedPresentation.presentationObservation,
                           let currentBinding = renewedPresentation.presentationBinding,
                           let previousObservation = population.presentationObservation {
                            population.presentationObservation = .init(
                                mixerVisible: previousObservation.mixerVisible,
                                isPlaying: previousObservation.isPlaying,
                                isRecording: previousObservation.isRecording,
                                uiLocale: previousObservation.uiLocale == currentObservation.uiLocale
                                    ? previousObservation.uiLocale : nil)
                            population.presentationBinding = currentBinding
                            originalPresentation = renewedPresentation
                        } else {
                            // Never publish the temporary strip focus after its
                            // verified inverse if fresh presentation custody could
                            // not be reacquired at the restored rail.
                            population.presentationBinding = nil
                        }
                    } else {
                        population.selectionAssociations = []
                        population.stable = false
                        population.uiEffects.reason = "association_population_moved"
                    }
                }
            } else if associationFocusPreparation != nil, let association {
                // An acknowledged AXFocused write owns an inverse even when
                // Logic has not exposed its landing yet. A false preparation
                // result therefore still runs the retained cleanup instead of
                // treating the currently observed rail focus as final.
                let restored = await association.restorePreparedPopulationFocus(
                    referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop)
                let populationReason = population.uiEffects.reason
                population.uiEffects = mergedEffects(population.uiEffects, association.effects)
                if restored { population.uiEffects.restoration = association.effects.restoration }
                population.uiEffects.reason = populationReason ?? association.effects.reason
                if !restored || association.effects.reason != nil
                    || (association.effects.navigationPerformed
                        && association.effects.restoration != "restored") {
                    population.stable = false
                }
            }
            // Compose only after the original selection observation has restored
            // and reconciled its rows. No pair is inferred for an unobserved strip.
            var selectedMixerPopulation: [AXMixerStripBinding.Binding]?
            if !sharedAcquisitionPerformed, !independentStripReadback, request.allowUINavigation, request.scope == .wholeProject,
               request.needsTracks, request.domains.contains(.strips), population.stable {
                if associationCapturedAfterStackExposure, let heldFocus = exposedHeaderFocus, let association,
                   association.effects.restoration == "restored", association.effects.reason == nil,
                   let owner = OwnedMixerObservationNavigation(window: heldFocus.window, runtime: runtime.logicRuntime,
                        expectedProject: navigationProject, requiresProjectReference: request.projectRef != nil,
                        referenceIsCurrent: navigationReferenceIsCurrent),
                   CFEqual(owner.focus, heldFocus.focus),
                   let tracks = population.tracks, tracks.count == owner.headers.count,
                   zip(tracks, owner.headers).allSatisfy({ row, header in
                       row.physicalBinding.map { CFEqual($0.header, header) && CFEqual($0.window, owner.window)
                           && $0.document.utf8.elementsEqual(owner.document.utf8) } == true
                   }) {
                    let pairs = population.selectionAssociations.filter { CFEqual($0.track.header, heldFocus.header) }
                    if pairs.count == 1, let pair = pairs.first {
                        // The original navigation baseline remains bound to the
                        // collapsed rail. This distinct exposed owner completes
                        // and inverses its focus excursion before stack cleanup.
                        selectedMixerPopulation = await owner.observeWholeStripSelectionFromRetainedHeader(
                            headerFocus: heldFocus, association: association, pair: pair,
                            readFocusScope: readFocusScope,
                            mouse: runtime.canPostEvents() ? runtime.observationMouseRuntime : nil,
                            stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                        exposedMixerEndEffects = owner.effects
                        population.uiEffects = mergedEffects(population.uiEffects, owner.effects)
                        if owner.effects.reason != nil
                            || (owner.effects.navigationPerformed && owner.effects.restoration != "restored") {
                            population.stable = false
                        }
                    }
                } else if let navigation {
                    selectedMixerPopulation = await navigation.observeWholeStripSelection(
                        readFocusScope: readFocusScope, stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                }
            }
            if population.stable, let selected = selectedMixerPopulation {
                let refreshed = try await readExposedSessionPopulation(request: request, fileReader: fileReader,
                    exposure: stackNavigationPerformed ? stackNavigation?.exposure : nil,
                    stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop)
                if refreshed.stable, let states = refreshed.strips, states.count == selected.count,
                   zip(states, selected).allSatisfy({ $0.physicalBinding?.matches($1) == true }) {
                    let pairs = population.selectionAssociations
                    let effects = population.uiEffects
                    population = refreshed
                    population.uiEffects = effects
                    population.selectionAssociations = pairs.filter { pair in
                        refreshed.tracks?.filter({ $0.physicalBinding?.matches(pair.track) == true }).count == 1
                            && states.filter({ $0.physicalBinding?.matches(pair.strip) == true }).count == 1
                    }
                    if population.selectionAssociations.count != pairs.count { population.stable = false }
                    if !population.selectionAssociations.isEmpty {
                        population.associationReadbackBoundary = await associationReadbackBoundary()
                    }
                    population.ownedMixerSelectedPopulation = selected
                } else { population.stable = false }
            }
            let routingStart = ContinuousClock.now
            if !independentStripReadback { population = try await collectRouting(population) }
            let routingDuration = routingStart.duration(to: .now)
            let disclosureExposures = request.domains.contains(.hierarchy) && population.stable
                ? stackNavigation?.capturedDisclosureExposures(in: population.tracks) ?? [] : []
            let stackEffects = await stackNavigation?.restore(stoppingWhen: stop) ?? .init()
            if let navigation {
                population.uiEffects = mergedEffects(population.uiEffects, await navigation.restore(stoppingWhen: stop))
                if population.uiEffects.navigationPerformed && population.uiEffects.restoration != "restored",
                   !independentStripReadback || navigation.effects.navigationPerformed {
                    population.stable = false
                }
                // A temporary reveal is not the state the user approves. Bookend the
                // original observation after restoration, without restoring an approved write.
                let restored = reusesAssociationPresentation
                    ? population : try? readPresentationBaseline(stoppingWhen: stopBeforeAXRead ?? stop)
                let matchingPresentation: SessionPopulationObservation.PresentationBinding? = {
                    guard let original = originalPresentation?.presentationBinding,
                          let current = restored?.presentationBinding else { return nil }
                    if original.matches(current) { return original }
                    guard reusesAssociationPresentation, let association, let renewal = routingPresentationRenewal,
                          original.matches(current, renewedThrough: renewal, originalAssociation: association)
                    else { return nil }
                    // Retain the freshly qualified owner, never the retired focus.
                    return current
                }()
                if let originalPresentation, let restored,
                   let observed = originalPresentation.presentationObservation,
                   let restoredObservation = restored.presentationObservation,
                   observed.matchesViewTransport(restoredObservation),
                   let matchingPresentation {
                    population.presentationObservation = .init(mixerVisible: observed.mixerVisible,
                        isPlaying: observed.isPlaying, isRecording: observed.isRecording,
                        uiLocale: observed.uiLocale == restoredObservation.uiLocale ? observed.uiLocale : nil)
                    population.presentationBinding = matchingPresentation
                } else {
                    population.presentationObservation = .init(mixerVisible: nil, isPlaying: nil, isRecording: nil)
                    population.presentationBinding = nil
                }
            } else if request.allowUINavigation && request.needsStrips {
                population.uiEffects.reason = "navigation_baseline_unavailable"
            }
            population.uiEffects = mergedEffects(stackEffects, population.uiEffects)
            // A wrong owner stops before any navigation. Merging restoration
            // receipts must not discard that refusal or mask a cleanup error.
            if association?.effects.reason == "association_wrong_owner", population.uiEffects.reason == nil {
                population.uiEffects.reason = "association_wrong_owner"
            }
            var restoredAssociationPopulation: SessionPopulationObservation.FreshPopulation?
            if stackEffects.navigationPerformed {
                population.hasCapturedTrackExposure = true
                // An ended capture is not a current cache reading. Independently acquire
                // the restored rail; failure never falls back to the expanded rows.
                if stackEffects.restoration == "restored" || stackEffects.restoration == "partially_restored",
                   let current = try? await readExposedSessionPopulation(request: request, fileReader: fileReader,
                    stoppingBeforeAXRead: stopBeforeAXRead ?? stop, stoppingWhen: stop), current.stable,
                   let currentPath = current.project?.filePath, let observedPath = population.project?.filePath,
                   currentPath.utf8.elementsEqual(observedPath.utf8),
                   stackNavigation?.matchesRestoredTracks(current.tracks) == true {
                    population.restoredTracks = current.tracks
                    restoredAssociationPopulation = current
                }
                if population.restoredTracks == nil || stackEffects.restoration != "restored" { population.stable = false }
            }
            if hiddenViewAssociationCaptureAttempted {
                if population.stable, stackEffects.restoration == "restored",
                   let restored = restoredAssociationPopulation,
                   let expandedTracks = population.tracks,
                   let restoredTracks = restored.tracks,
                   let restoredStrips = restored.strips,
                   let association,
                   hiddenViewAssociationPairs.count == association.headers.count,
                   let renewed = HeldSelectionAssociation(
                        window: association.window, logic: runtime.logicRuntime,
                        expectedProject: navigationProject,
                        requiresProjectReference: request.projectRef != nil,
                        allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true),
                   restoredTracks.count == renewed.headers.count,
                   zip(restoredTracks, renewed.headers).allSatisfy({ row, header in
                        row.physicalBinding.map {
                            CFEqual($0.window, renewed.window) && CFEqual($0.header, header)
                                && $0.document.utf8.elementsEqual(renewed.document.utf8)
                        } == true
                   }),
                   restoredStrips.count == renewed.strips.count,
                   zip(restoredStrips, renewed.strips).allSatisfy({ row, strip in
                        row.physicalBinding.map {
                            CFEqual($0.window, renewed.window) && CFEqual($0.mixer, renewed.mixer)
                                && CFEqual($0.strip, strip)
                                && $0.document.utf8.elementsEqual(renewed.document.utf8)
                        } == true
                   }), renewed.permitsRead(), await navigationReferenceIsCurrent(), !stop() {
                    readFocusScope?.retainAssociation(renewed)
                    let renewedPairs = await renewed.observe(
                        referenceIsCurrent: navigationReferenceIsCurrent,
                        stoppingWhen: stop, allHeldHeaders: true,
                        populationReadDuration: .zero)
                    population.uiEffects = mergedEffects(population.uiEffects, renewed.effects)
                    let reconciled = Self.reconciledHiddenViewAssociations(
                        expandedTracks: expandedTracks,
                        restoredTracks: restoredTracks, restoredStrips: restoredStrips,
                        renewedPairs: renewedPairs)
                    let renewedPermits = renewed.permitsRead()
                    let referenceCurrent = await navigationReferenceIsCurrent()
                    let stopped = stop()
                    if renewed.effects.reason == nil,
                       renewed.effects.navigationPerformed,
                       renewed.effects.restoration == "restored",
                       !renewedPairs.isEmpty,
                       let reconciled, renewedPermits, referenceCurrent, !stopped {
                        population.tracks = reconciled.tracks
                        population.strips = reconciled.strips
                        population.selectionAssociations = reconciled.pairs
                        population.associationReadbackBoundary = await associationReadbackBoundary()
                    } else {
                        population.stable = false
                        population.uiEffects.reason = population.uiEffects.reason
                            ?? "association_population_moved"
                    }
                } else {
                    population.stable = false
                    population.uiEffects.reason = population.uiEffects.reason
                        ?? "association_population_moved"
                }
            }
            if population.stable, stackEffects.restoration == "restored" {
                population.disclosureExposures = disclosureExposures
            }
            let cleanupStart = ContinuousClock.now
            let regionsRestored = regionSelection?.restore(runtime: runtime.logicRuntime, effects: &population.uiEffects)
            if regionsRestored == false {
                let regionOnly = population.uiEffects.reason == "region_selection_not_restored"
                let currentDocument = regionOnly ? regionSelection?.current(runtime.logicRuntime) : false
                if currentDocument != true || request.scope != .wholeProject
                    || (!request.nameAssociationsOnly && Set(request.domains) != Set([.tracks, .strips, .associations])) {
                    population.stable = false
                }
            }
            if drawEffects.navigationPerformed {
                var drawn = drawEffects
                if population.stable, association != nil, originalMixerLayout != nil {
                    // settleMixerScroll below compares with the first layout and reports what is left.
                    drawn.restoration = "restored"
                    drawn.changed.removeAll { $0 == "mixer_horizontal_viewport" }
                    drawn.mixerOriginBefore = nil; drawn.mixerOriginAfter = nil
                }
                population.uiEffects = mergedEffects(population.uiEffects, drawn)
                population.uiEffects.mixerOriginBefore = population.uiEffects.mixerOriginBefore ?? drawn.mixerOriginBefore
                population.uiEffects.mixerOriginAfter = population.uiEffects.mixerOriginAfter ?? drawn.mixerOriginAfter
            }
            if population.stable, population.uiEffects.navigationPerformed, let association, let originalMixerLayout {
                var firstStripIsAudio = false
                if let source = population.strips?.first?.inputObservation?.source,
                   case .physical = InputAssignment.classifiedMenuTitle(source) { firstStripIsAudio = true }
                // Scroll To > Audio was the last thing the visit did; it would only land there again.
                if let landed = drawEffects.mixerOriginAfter, let first = association.mixerLayout()?.strips.first,
                   landed == [Double(first.minX), Double(first.minY)] { firstStripIsAudio = false }
                // A routing menu retires the strips the first association holds; its successor still reads them.
                if await !(routingScope ?? association).settleMixerScroll(from: originalMixerLayout, firstStripIsAudio: firstStripIsAudio,
                    effects: &population.uiEffects, referenceIsCurrent: navigationReferenceIsCurrent, stoppingWhen: stop) {
                    population.stable = false
                }
            }
            if request.domains.contains(.associations) {
                func ms(_ d: Duration) -> Int64 { d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000 }
                let setup = acquisitionStart.duration(to: populationReadStarted)
                let readback = populationReadStarted.duration(to: cleanupStart) - populationReadDuration - associationDuration
                let orderedCount = population.selectionAssociations.filter {
                    $0.source == "held_name_order" || $0.source == "held_unique_order_selected_child"
                }.count
                let selectedBefore = regionSelection?.before.regions.filter { $0.selected }.count
                Log.info("association_timing tracks=\(population.tracks?.count ?? 0) pairs=\(population.selectionAssociations.count)"
                    + " ordered=\(orderedCount) selection_writes=\(association?.selectionWrites ?? 0)"
                    + " selected_regions_before=\(selectedBefore ?? -1) setup_ms=\(ms(setup))"
                    + " population_ms=\(ms(populationReadDuration)) association_ms=\(ms(associationDuration))"
                    + " routing_ms=\(ms(routingDuration)) readback_restore_ms=\(ms(readback - routingDuration)) region_ms=\(ms(cleanupStart.duration(to: .now)))", subsystem: "ax")
            }
            // Population renewal replaces the samples after selection and Select All.
            // Carry the per-header refusal only onto the final held population.
            if population.stable, let association, let tracks = population.tracks {
                func retained(_ i: Int) -> Bool {
                    tracks.indices.contains(i) && association.headers.indices.contains(i)
                        && tracks[i].physicalBinding.map { CFEqual($0.header, association.headers[i]) } == true
                }
                population.unresolvedSharedHeaders = association.unresolvedSharedHeaders.filter(retained)
                population.unchangedSelectionHeaders = association.unchangedSelectionHeaders.filter(retained)
            }
            try SessionPopulationObservation.requireOwnedAcquisition()
            population.uiEffects = mergedEffects(population.uiEffects, entryEffects)
            return population
        } catch {
            Log.info("Population acquisition failed: \(error)", subsystem: "ax")
            if association?.hasPreparedPopulationFocusToRestore == true {
                _ = await association?.restorePreparedPopulationFocusAfterInterruptedRead(
                    referenceIsCurrent: navigationReferenceIsCurrent)
            }
            let stack = await stackNavigation?.restoreAfterInterruptedRead(stoppingWhen: stop) ?? .init()
            let mixer = await navigation?.restore(stoppingWhen: stop) ?? .init()
            var effects = mergedEffects(routingEffects,
                mergedEffects(exposedMixerEndEffects,
                    mergedEffects(association?.effects ?? .init(), mergedEffects(stack, mergedEffects(mixer, drawEffects)))))
            effects = mergedEffects(effects, entryEffects)
            regionSelection?.restore(runtime: runtime.logicRuntime, effects: &effects)
            throw SessionPopulationObservation.NavigationAcquisitionError(cause: error, effects: effects)
        }
    }

    /// Host metadata is captured beside the same held project's window/app. It does not
    /// qualify population or a sort leaf; unknown metadata does not poison view reads.
    private func readObservedHost(in window: AXUIElement, checking check: () throws -> Void) throws
        -> (locale: String?, version: ProcessUtils.LogicHostObservation?) {
        try check()
        let logic = runtime.logicRuntime
        guard let pid = logic.logicProPID(), let app = AXLogicProElements.appRoot(runtime: logic),
              let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
              CFEqual(main, window) else { return (nil, nil) }
        try check()
        let reading = AXLogicProElements.logicUILocaleIdentifierRead(runtime: logic)
        let version = logic.observeHost(pid)
        try check()
        guard logic.logicProPID() == pid, let currentApp = AXLogicProElements.appRoot(runtime: logic), CFEqual(app, currentApp),
              let current: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: logic.ax),
              CFEqual(current, window) else { return (nil, nil) }
        try check()
        if case .locale(let locale) = reading { return (locale, version) }
        return (nil, version)
    }

    private func readPresentationBaseline(stoppingWhen stop: @Sendable () -> Bool) throws -> SessionPopulationObservation.FreshPopulation? {
        func check() throws {
            try SessionPopulationObservation.requireOwnedAcquisition()
            if stop() { throw SessionPopulationObservation.AcquisitionError.textEditing }
        }
        try check()
        let logic = runtime.logicRuntime
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: logic),
              let title = AXHelpers.getTitle(window, runtime: logic.ax),
              case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic) else { return nil }
        let hostBefore = try readObservedHost(in: window, checking: check)
        let lookup = try AXLogicProElements.mixerPopulationAreaLookup(in: window, runtime: logic,
            requiresCompleteAbsence: true, checking: check)
        let transport = try AXLogicProElements.observedTransportActivity(in: window, runtime: logic, checking: check)
        try check()
        guard case .found(let current) = AXLogicProElements.arrangeWindowRead(runtime: logic), CFEqual(window, current),
              AXHelpers.getTitle(window, runtime: logic.ax)?.utf8.elementsEqual(title.utf8) == true,
              case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
              currentDocument.utf8.elementsEqual(document.utf8) else { return nil }
        let hostAfter = try readObservedHost(in: window, checking: check)
        let locale = hostBefore.locale == hostAfter.locale ? hostBefore.locale : nil
        try check()
        let visible: Bool?
        switch lookup.lookup {
        case .found: visible = true
        case .notFound: visible = false
        case .childrenUnread: visible = nil
        }
        let now = Date()
        return .init(project: nil, tracks: nil, strips: nil, fileTrackCount: nil, beganAt: now, endedAt: now, stable: true,
            presentationObservation: .init(mixerVisible: visible, isPlaying: transport?.isPlaying, isRecording: transport?.isRecording,
                uiLocale: locale),
            hostObservation: hostBefore.version == hostAfter.version ? hostBefore.version : nil,
            presentationBinding: .init(window: window, title: title, document: document,
                mixer: lookup.binding?.mixer, transport: transport, runtime: logic, uiLocale: locale,
                mixerOwners: lookup.binding?.owners ?? []))
    }

    private static func isGenericSlotCaption(_ name: String) -> Bool {
        [AXLocalePolicy.audioPluginSlotLabel, AXLocalePolicy.unassignedInputSlotLabel,
         AXLocalePolicy.outputPopupOutputSubmenuTitle, AXLocalePolicy.sendButtonPlaceholder].contains { $0.matches(name, mode: .exact) }
    }

    /// Only unknown, unrequested routing displays may gain information. Callers
    /// retain complete native custody and corroborate the result with a second
    /// fresh read; this comparison grants no binding or mutation authority.
    static func onlyPeerDisplaysBecameReadable(before: [ChannelStripState], after: [ChannelStripState],
                                             protecting protected: [AXMixerStripBinding.Binding]) -> Bool {
        guard before.count == after.count else { return false }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var refined = false
        for (old, new) in zip(before, after) {
            guard let oldBytes = try? encoder.encode(old), let newBytes = try? encoder.encode(new) else { return false }
            if oldBytes == newBytes { continue }
            guard let oldOwner = old.physicalBinding, let newOwner = new.physicalBinding,
                  !protected.contains(where: { $0.matches(oldOwner) || $0.matches(newOwner) }) else { return false }
            var comparable = new
            if old.input == nil, old.inputObservation == .init(state: .unreadable, source: nil),
               new.inputObservation?.state == .observedSource,
               let source = new.inputObservation?.source, !source.isEmpty,
               new.input?.utf8.elementsEqual(source.utf8) == true,
               let slot = new.inputSlotBinding, slot.owner.matches(newOwner),
               slot.source.utf8.elementsEqual(source.utf8) {
                comparable.input = old.input; comparable.inputObservation = old.inputObservation
            }
            // The generic Output caption identifies no control or destination.
            if let oldOutput = old.output,
               AXLocalePolicy.outputPopupOutputSubmenuTitle.matches(oldOutput, mode: .exact),
               OutputAssignment.observed(slotLabel: oldOutput) == nil,
               let newOutput = new.output, OutputAssignment.observed(slotLabel: newOutput) != nil {
                comparable.output = old.output
                comparable.outputObservation = old.outputObservation
            }
            // The same strip outside the view names its inserts only once Logic draws it (LB-204). A row with a slot's
            // generic caption may get any value or go; every named insert stays, in its order.
            if comparable.input != new.input || comparable.output != new.output {
                var rest = new.plugins[...]
                let named = old.plugins.filter { !isGenericSlotCaption($0.name) }
                if named.count < old.plugins.count, named.allSatisfy({ insert in
                    guard let at = rest.firstIndex(where: { $0.name.utf8.elementsEqual(insert.name.utf8) && $0.isBypassed == insert.isBypassed })
                    else { return false }
                    rest = rest[(at + 1)...]
                    return true
                }) { comparable.plugins = old.plugins }
            }
            guard (try? encoder.encode(comparable)) == oldBytes else { return false }
            refined = true
        }
        return refined
    }

    /// Logic animates non-active track-header Mute and Solo checkboxes between
    /// AXValue -1 (unread) and 0 (off) while another track is soloed. Within a
    /// census that still contains an explicit Solo-on witness, retain only
    /// explicit on readings for those two controls. A changed Solo owner, a
    /// true toggle change, or a census without active Solo remains exact.
    static func soloPresentationSafeTrackStates(_ states: [TrackState]?) -> [TrackState]? {
        guard var states, states.contains(where: { $0.isSoloed == true }) else { return states }
        for index in states.indices {
            if states[index].isMuted != true { states[index].isMuted = nil }
            if states[index].isSoloed != true { states[index].isSoloed = nil }
        }
        return states
    }

    struct SinglePageEnd {
        let rail: AXUIElement
        let headerScroll: AXUIElement
        let workspace: AXUIElement
        let content: AXUIElement
        let scrollbar: AXUIElement
        let viewport: CGRect
        let frames: [CGRect]
        func matches(_ other: Self?) -> Bool {
            guard let other else { return false }
            return CFEqual(rail, other.rail) && CFEqual(headerScroll, other.headerScroll)
                && CFEqual(workspace, other.workspace) && CFEqual(content, other.content)
                && CFEqual(scrollbar, other.scrollbar) && viewport == other.viewport && frames == other.frames
        }
    }
    // Independent end evidence for a fully shown, unvirtualized page.
    static func singlePageEnd(
        _ headers: [AXUIElement], in window: AXUIElement, runtime logic: AXLogicProElements.Runtime,
        checking checkAXRead: () throws -> Void, permittingRead: () -> Bool
    ) rethrows -> SinglePageEnd? {
        guard !headers.isEmpty else { return nil }
        guard let rail: AXUIElement = AXHelpers.getAttribute(headers[0], kAXParentAttribute as String, runtime: logic.ax),
              let headerScroll: AXUIElement = AXHelpers.getAttribute(rail, kAXParentAttribute as String, runtime: logic.ax),
              AXHelpers.getRole(headerScroll, runtime: logic.ax) == kAXScrollAreaRole as String,
              let split: AXUIElement = AXHelpers.getAttribute(headerScroll, kAXParentAttribute as String, runtime: logic.ax),
              AXHelpers.getRole(split, runtime: logic.ax) == kAXSplitGroupRole as String,
              case .success(let siblings) = AXHelpers.childrenResult(split, runtime: logic.ax),
              siblings.filter({ CFEqual($0, headerScroll) }).count == 1 else { return nil }
        func frame(_ element: AXUIElement) -> CGRect? {
            let geometry = AXHelpers.getNonHelpAttributes(element,
                [kAXPositionAttribute, kAXSizeAttribute] as [String], runtime: logic.ax,
                permittingRead: permittingRead)
            guard case .success(.some(let p)) = geometry[0],
                  case .success(.some(let s)) = geometry[1],
                  let point = AXHelpers.point(fromRawAttribute: p), let size = AXHelpers.size(fromRawAttribute: s),
                  point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: point, size: size)
        }
        var candidates: [(AXUIElement, AXUIElement, [AXUIElement])] = []
        for sibling in siblings where !CFEqual(sibling, headerScroll) {
            try checkAXRead()
            guard let role = AXHelpers.getRole(sibling, runtime: logic.ax) else { return nil }
            guard role == kAXScrollAreaRole as String else { continue }
            guard case .success(let children) = AXHelpers.childrenResult(sibling, runtime: logic.ax) else { return nil }
            var contents: [AXUIElement] = []
            for child in children {
                guard let role = AXHelpers.getRole(child, runtime: logic.ax) else { return nil }
                if role == kAXGroupRole as String,
                   AXLocalePolicy.trackContentExplicit.matches(AXHelpers.getDescription(child, runtime: logic.ax)) {
                    contents.append(child)
                }
            }
            if contents.count == 1 { candidates.append((sibling, contents[0], children)) }
        }
        guard candidates.count == 1, let (workspace, content, children) = candidates.first,
              let viewport = frame(headerScroll) else { return nil }
        var vertical: [AXUIElement] = []
        for child in children where AXHelpers.getRole(child, runtime: logic.ax) == kAXScrollBarRole as String {
            guard let orientation: String = AXHelpers.getAttribute(child, kAXOrientationAttribute as String, runtime: logic.ax) else { return nil }
            if orientation == kAXVerticalOrientationValue as String { vertical.append(child) }
        }
        guard vertical.count == 1, let scrollbar = vertical.first else { return nil }
        var frames: [CGRect] = []
        for header in headers {
            try checkAXRead()
            guard let current = frame(header), viewport.contains(current),
                  frames.last.map({ $0.maxY <= current.minY }) ?? true else { return nil }
            frames.append(current)
        }
        guard case .success(let currentRows) = AXHelpers.childrenResult(rail, runtime: logic.ax),
              currentRows.count == headers.count && zip(currentRows, headers).allSatisfy({ CFEqual($0, $1) }),
              case .success(let currentChildren) = AXHelpers.childrenResult(workspace, runtime: logic.ax),
              currentChildren.count == children.count && zip(currentChildren, children).allSatisfy({ CFEqual($0, $1) }),
              let owner: AXUIElement = AXHelpers.getAttribute(scrollbar, kAXWindowAttribute as String, runtime: logic.ax), CFEqual(owner, window),
              let parent: AXUIElement = AXHelpers.getAttribute(scrollbar, kAXParentAttribute as String, runtime: logic.ax), CFEqual(parent, workspace),
              case .success(.some(let enabled)) = AXHelpers.getAttributeResult(scrollbar, kAXEnabledAttribute as String,
                runtime: logic.ax) as Result<NSNumber?, AXHelpers.AXStatusError>, enabled.doubleValue == 0,
              case .success(.some(let value)) = AXHelpers.getAttributeResult(scrollbar, kAXValueAttribute as String,
                runtime: logic.ax) as Result<NSNumber?, AXHelpers.AXStatusError>,
              // Logic exposes either endpoint for a disabled, non-scrollable page.
              // Interior/invalid values still cannot establish the independent end.
              value.doubleValue == 0 || value.doubleValue == 1 else { return nil }
        // Renew deciding metadata/geometry after the value read: an old
        // scrollbar can still answer after its actual owner replaced it.
        guard AXHelpers.getRole(scrollbar, runtime: logic.ax) == kAXScrollBarRole as String,
              let orientationAfter: String = AXHelpers.getAttribute(scrollbar, kAXOrientationAttribute as String, runtime: logic.ax),
              orientationAfter == kAXVerticalOrientationValue as String,
              let ownerAfter: AXUIElement = AXHelpers.getAttribute(scrollbar, kAXWindowAttribute as String, runtime: logic.ax), CFEqual(ownerAfter, window),
              let parentAfter: AXUIElement = AXHelpers.getAttribute(scrollbar, kAXParentAttribute as String, runtime: logic.ax), CFEqual(parentAfter, workspace),
              frame(headerScroll) == viewport, zip(headers, frames).allSatisfy({ frame($0) == $1 }),
              case .success(.some(let enabledAfter)) = AXHelpers.getAttributeResult(scrollbar, kAXEnabledAttribute as String,
                runtime: logic.ax) as Result<NSNumber?, AXHelpers.AXStatusError>, enabledAfter.doubleValue == 0,
              case .success(let decidingRows) = AXHelpers.childrenResult(rail, runtime: logic.ax),
              decidingRows.count == headers.count && zip(decidingRows, headers).allSatisfy({ CFEqual($0, $1) }),
              case .success(let decidingChildren) = AXHelpers.childrenResult(workspace, runtime: logic.ax),
              decidingChildren.count == children.count && zip(decidingChildren, children).allSatisfy({ CFEqual($0, $1) })
        else { return nil }
        return .init(rail: rail, headerScroll: headerScroll, workspace: workspace, content: content,
            scrollbar: scrollbar, viewport: viewport, frames: frames)
    }

    private func readExposedSessionPopulation(
        request: SessionPopulationObservation.Request,
        fileReader: LogicProjectFileReader.Runtime,
        exposure: AXTrackBinding.Exposure? = nil,
        preparingBookend: ((Duration, @escaping (Bool) throws -> SessionPopulationObservation.FreshPopulation) -> Void)? = nil,
        stoppingBeforeAXRead stopBeforeAXRead: @escaping @Sendable () -> Bool,
        stoppingWhen stop: @escaping @Sendable () -> Bool
    ) async throws -> SessionPopulationObservation.FreshPopulation {
        let beganAt = Date()
        let logic = runtime.logicRuntime
        let wantsTracks = request.needsTracks
        let wantsStrips = request.needsStrips
        typealias HiddenView = AXLogicProElements.HiddenTrackViewRead
        func sameHiddenView(_ lhs: HiddenView?, _ rhs: HiddenView?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (.some(let a), .some(let b)): return (CFEqual(a.control, b.control) || isDead(a.control)) && a.shown == b.shown
            default: return false
            }
        }
        // Reuse this read's physical headers. No independent rail scanner or Help
        // query: the native legend and header scroll live in sibling split groups.
        func readHiddenView(_ headers: [AXUIElement]?, in window: AXUIElement) -> HiddenView? {
            guard let headers else { return nil }
            let reading = AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: logic, exposure: exposure)
            exposure?.observeHiddenView(control: reading?.control, shown: reading?.shown)
            return reading
        }
        func readSinglePageEnd(_ headers: [AXUIElement]?, tracks: [TrackState]?,
                               hiddenView: HiddenView?, in window: AXUIElement) throws -> SinglePageEnd? {
            guard request.scope == .wholeProject, hiddenView?.shown == true,
                  let headers, !headers.isEmpty, let tracks, tracks.count == headers.count,
                  tracks.allSatisfy({ $0.isStackHeader == false || ($0.isStackHeader == true && $0.stackCollapsed == false) }) else { return nil }
            return try Self.singlePageEnd(headers, in: window, runtime: logic, checking: checkAXRead,
                permittingRead: { (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil })
        }
        struct SelectedTrackRead {
            let rail: AXUIElement
            let headers: [AXUIElement]
        }
        // This witnesses only the selected set, not the end of the whole rail.
        // Unknown, foreign or duplicated selected children cannot certify it.
        func readSelectedTracks(_ headers: [AXUIElement]?, states: [TrackState]?, in window: AXUIElement) throws -> SelectedTrackRead? {
            guard request.scope == .selection, let headers, let states, states.count == headers.count,
                  let rail = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: logic,
                    observingExposure: exposure) else { return nil }
            try check()
            func selectedChildren() -> [AXUIElement]? {
                guard case .success(.some(let children)) = AXHelpers.getAttributeResult(rail,
                    kAXSelectedChildrenAttribute as String, runtime: logic.ax) as Result<[AXUIElement]?, AXHelpers.AXStatusError> else { return nil }
                return children
            }
            guard let selected = selectedChildren(),
                  case .success(let children) = AXHelpers.childrenResult(rail, runtime: logic.ax) else { return nil }
            exposure?.observeHeaders(children)
            var observed: [AXUIElement] = []
            var seen: [AXUIElement] = []
            for (header, state) in zip(headers, states) {
                try check()
                guard !seen.contains(where: { CFEqual($0, header) }),
                      children.filter({ CFEqual($0, header) }).count == 1,
                      let parent: AXUIElement = AXHelpers.getAttribute(header, kAXParentAttribute as String, runtime: logic.ax),
                      CFEqual(parent, rail),
                      case .success(.some(let isSelected)) = AXHelpers.getAttributeResult(header,
                        kAXSelectedAttribute as String, runtime: logic.ax) as Result<Bool?, AXHelpers.AXStatusError>,
                      state.selectionReadback == isSelected,
                      selected.filter({ CFEqual($0, header) }).count == (isSelected ? 1 : 0) else { return nil }
                seen.append(header)
                if isSelected { observed.append(header) }
            }
            guard observed.count == selected.count, let final = selectedChildren(),
                  final.count == selected.count,
                  zip(final, selected).allSatisfy({ CFEqual($0, $1) }) else { return nil }
            try check()
            return .init(rail: rail, headers: observed)
        }
        func sameSelectedTracks(_ lhs: SelectedTrackRead?, _ rhs: SelectedTrackRead?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (.some(let a), .some(let b)):
                return CFEqual(a.rail, b.rail) && sameElements(a.headers, b.headers)
            default: return false
            }
        }
        struct Read {
            let title: String?
            let document: String?
            let documentReadable: Bool
            let headers: [AXUIElement]?
            let mixer: AXUIElement?
            let mixerBinding: AXLogicProElements.MixerAreaBinding?
            let mixerOwners: [AXUIElement]
            let stripElements: [AXUIElement]?
            let tracks: [TrackState]?
            let strips: [ChannelStripState]?
            let presentation: AXLogicProElements.MixerPresentationRead?
            let mixerVisible: Bool?
            let transport: AXLogicProElements.ObservedTransportActivity?
            let uiLocale: String?
            let hostObservation: ProcessUtils.LogicHostObservation?
            let hiddenView: HiddenView?
            let singlePageEnd: SinglePageEnd?
            let selectedTracks: SelectedTrackRead?
        }
        func check() throws {
            try SessionPopulationObservation.requireOwnedAcquisition()
            if stop() { throw SessionPopulationObservation.AcquisitionError.textEditing }
        }
        // The poller can separate cheap lifecycle/latch checks from full focus
        // acquisition. Other callers retain their original per-read stop callback.
        func checkAXRead() throws {
            try SessionPopulationObservation.requireOwnedAcquisition()
            if stopBeforeAXRead() { throw SessionPopulationObservation.AcquisitionError.textEditing }
        }
        var trackFailure: AXLogicProElements.TrackRailFailure?
        func observeTrackFailure(_ failure: AXLogicProElements.TrackRailFailure) {
            let earlier = trackFailure?.failedReads ?? 0
            trackFailure = failure
            trackFailure?.failedReads = earlier + 1
        }
        /// Every listing of one inspection may use the kept list, or the readings never agree beside a high Mixer (#2075).
        func trackHeaders(in window: AXUIElement,
                          observingFailure: ((AXLogicProElements.TrackRailFailure) -> Void)? = nil) -> AXLogicProElements.TrackHeaderRead {
            UndrawnTrackList.$isPermitted.withValue(true) {
                AXLogicProElements.allTrackHeadersRead(in: window, runtime: logic,
                    observingExposure: exposure, observingFailure: observingFailure)
            }
        }
        func read(in window: AXUIElement) throws -> Read {
            try check()
            let title = AXHelpers.getTitle(window, runtime: logic.ax)
            let document: String?
            let documentReadable: Bool
            switch AXLogicProElements.projectPickerDocumentRead(window, runtime: logic) {
            case .success(let value): document = value; documentReadable = true
            case .failure: document = nil; documentReadable = false
            }
            try check()
            var headers: [AXUIElement]?
            var tracks: [TrackState]?
            if wantsTracks,
               case .read(let observed) = trackHeaders(in: window, observingFailure: observeTrackFailure) {
                headers = observed
                exposure?.observeHeaders(observed)
                tracks = Self.readTrackStates(from: observed, in: window, runtime: logic, exposure: exposure,
                    readingTypeHelp: false, stoppingWhen: stop).states
            }
            try check()
            var mixer: AXUIElement?
            var stripElements: [AXUIElement]?
            var strips: [ChannelStripState]?
            var presentation: AXLogicProElements.MixerPresentationRead?
            let lookup = try AXLogicProElements.mixerPopulationAreaLookup(in: window, runtime: logic,
                requiresCompleteAbsence: true, observingExposure: exposure, checking: checkAXRead)
            let mixerVisible: Bool?
            switch lookup.lookup {
            case .found: mixerVisible = true
            case .notFound: mixerVisible = false
            case .childrenUnread: mixerVisible = nil
            }
            mixer = lookup.binding?.mixer
            if wantsStrips {
                try check()
                if let binding = lookup.binding {
                    mixer = binding.mixer
                    presentation = try AXLogicProElements.mixerPresentationRead(binding: binding, runtime: logic.ax, checking: checkAXRead)
                    try check()
                    if let enumeration = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: binding.mixer, runtime: logic.ax) {
                        stripElements = enumeration.strips
                        strips = Self.readChannelStrips(from: enumeration.strips, runtime: logic,
                            window: window, mixer: binding.mixer,
                            // Routing/association bookends still need physical strips,
                            // but classify inserts only for a requested strip footprint.
                            // Default and explicit strip requests retain the full chain.
                            readingPlugins: request.domains.contains(.strips),
                            readingRouting: request.domains.contains(.strips) || request.domains.contains(.routing),
                            readingScalarHelp: false, namesOnly: request.nameAssociationsOnly,
                            batchingRouting: request.domains.contains(.routing), stoppingWhen: stop)
                    }
                }
            }
            let transport = try AXLogicProElements.observedTransportActivity(in: window, runtime: logic,
                observingExposure: exposure, checking: checkAXRead)
            let host = try readObservedHost(in: window, checking: checkAXRead)
            let hiddenView = wantsTracks ? readHiddenView(headers, in: window) : nil
            let singlePageEnd = wantsTracks ? try readSinglePageEnd(headers, tracks: tracks, hiddenView: hiddenView, in: window) : nil
            let selectedTracks = wantsTracks ? try readSelectedTracks(headers, states: tracks, in: window) : nil
            try check()
            return Read(title: title, document: document, documentReadable: documentReadable,
                        headers: headers, mixer: mixer, mixerBinding: lookup.binding, mixerOwners: lookup.binding?.owners ?? [],
                        stripElements: stripElements, tracks: tracks, strips: strips,
                        presentation: presentation, mixerVisible: mixerVisible, transport: transport, uiLocale: host.locale,
                        hostObservation: host.version,
                        hiddenView: hiddenView, singlePageEnd: singlePageEnd, selectedTracks: selectedTracks)
        }
        func sameElements(_ lhs: [AXUIElement]?, _ rhs: [AXUIElement]?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (.some(let a), .some(let b)):
                return a.count == b.count && zip(a, b).allSatisfy { CFEqual($0, $1) }
            default: return false
            }
        }
        /// Rows that Logic drew anew between two readings (LB-251): the earlier element is dead and the later one stands in
        /// its place. Their values are compared on their own. A living element that is another one is a change.
        func isDead(_ element: AXUIElement) -> Bool {
            let role: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                element, kAXRoleAttribute as String, runtime: logic.ax)
            guard case .failure(let error) = role else { return false }
            return error.raw == AXError.invalidUIElement.rawValue
        }
        func sameRows(_ lhs: [AXUIElement]?, _ rhs: [AXUIElement]?) -> Bool {
            guard let lhs, let rhs else { return lhs == nil && rhs == nil }
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { CFEqual($0, $1) || isDead($0) }
        }
        func sameBytes(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (.some(let a), .some(let b)): return a.utf8.elementsEqual(b.utf8)
            default: return false
            }
        }
        func sameValues<T: Encodable>(_ lhs: T?, _ rhs: T?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (.some(let a), .some(let b)):
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                guard let encodedA = try? encoder.encode(a), let encodedB = try? encoder.encode(b) else { return false }
                return encodedA == encodedB
            default: return false
            }
        }
        var last = SessionPopulationObservation.FreshPopulation(
            project: nil, tracks: nil, strips: nil, fileTrackCount: nil,
            beganAt: beganAt, endedAt: beganAt, stable: false
        )
        // A retry may stabilize the population, but must not adopt another input control
        // after this acquisition observed custody loss on the same physical owner.
        var changedInputOwners: [AXMixerStripBinding.Binding] = []
        var firstInputSlots: [AXMixerInputSlotBinding] = []
        func observeInputContinuity(_ before: [ChannelStripState]?, _ after: [ChannelStripState]?) {
            // A stable pair can still precede another population retry. Keep its first
            // native witness; an unread population cannot erase an earlier deciding read.
            for strip in (before ?? []) + (after ?? []) {
                guard let slot = strip.inputSlotBinding else { continue }
                let initial = firstInputSlots.filter { $0.owner.matches(slot.owner) }
                if initial.isEmpty { firstInputSlots.append(slot) }
                else if !initial.allSatisfy({ $0.matches(slot) }),
                        !changedInputOwners.contains(where: { $0.matches(slot.owner) }) {
                    changedInputOwners.append(slot.owner)
                }
            }
            for strip in before ?? [] {
                guard let owner = strip.physicalBinding else { continue }
                let matches = (after ?? []).filter { $0.physicalBinding?.matches(owner) == true }
                guard matches.count == 1 else { continue }
                let sameInput: Bool
                switch (strip.inputSlotBinding, matches[0].inputSlotBinding) {
                case (nil, nil): sameInput = true
                case (.some(let a), .some(let b)): sameInput = a.matches(b)
                default: sameInput = false
                }
                if !sameInput, !changedInputOwners.contains(where: { $0.matches(owner) }) {
                    changedInputOwners.append(owner)
                }
            }
        }
        func inputSafeStates(_ states: [ChannelStripState]?) -> [ChannelStripState]? {
            states?.map { state in
                guard let owner = state.physicalBinding,
                      changedInputOwners.contains(where: { $0.matches(owner) }) else { return state }
                var unknown = state
                unknown.inputSlotBinding = nil
                unknown.input = nil
                unknown.inputObservation = .init(state: .unreadable, source: nil)
                return unknown
            }
        }
        for _ in 0..<3 {
            try check()
            guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: logic) else {
                return .init(project: nil, tracks: nil, strips: nil, fileTrackCount: nil,
                             beganAt: beganAt, endedAt: Date(), stable: true)
            }
            let firstReadStarted = ContinuousClock.now
            let before = try read(in: window)
            var path: String?
            if let document = before.document, let url = URL(string: document), url.isFileURL,
               url.host == nil || url.host == "" || url.host == "localhost",
               let validated = LogicProjectFileReader.validatePath(url.path) {
                path = validated.bundle.path
            }
            let metadata: LogicProjectMetadata?
            if let path { metadata = await LogicProjectFileReader.readPath(path, runtime: fileReader) }
            else { metadata = nil }
            try check()
            let saved: SavedTrackRail?
            if request.scope == .wholeProject, before.hiddenView?.shown != false,
               let document = before.document, let count = metadata?.trackCount,
               let tracks = before.tracks, tracks.allSatisfy({ $0.hideButtonReadback != true }) {
                saved = SavedTrackRail.read(document: document, window: window, ax: logic.ax, reader: fileReader,
                    live: tracks.map { .init(name: $0.name, isStackHeader: $0.isStackHeader, collapsed: $0.stackCollapsed) }, count: count)
            } else { saved = nil }
            try check()
            let first = SessionPopulationObservation.FreshPopulation(
                project: before.title.map { .init(name: Self.projectName(fromWindowTitle: $0), filePath: path, source: "ax_request_read") },
                tracks: before.tracks, strips: before.strips, fileTrackCount: metadata?.trackCount,
                beganAt: beganAt, endedAt: Date(), stable: false,
                mixerPresentation: before.presentation?.presentation, hiddenTracksShown: before.hiddenView?.shown)
            func finishBookend(_ sharedRead: Bool) throws -> SessionPopulationObservation.FreshPopulation {
                try check()
                let after = try read(in: window)
                observeInputContinuity(before.strips, after.strips)
                let beforeTracks = Self.soloPresentationSafeTrackStates(before.tracks)
                let afterTracks = Self.soloPresentationSafeTrackStates(after.tracks)
                let beforeStrips = inputSafeStates(before.strips)
                let afterStrips = inputSafeStates(after.strips)
                let sameWindow: Bool
                if case .found(let current) = AXLogicProElements.arrangeWindowRead(runtime: logic) {
                    sameWindow = CFEqual(window, current)
                } else { sameWindow = false }
                // The retained arrays precede the row reads. A disclosure can close during
                // the last row's deciding read while both copied arrays still look equal.
                var currentHeaders: [AXUIElement]?
                var sameStackExposure = true
                if wantsTracks, after.tracks != nil {
                    try check()
                    if case .read(let observed) = trackHeaders(in: window) {
                        currentHeaders = observed
                        exposure?.observeHeaders(observed)
                        if let states = after.tracks, states.count == observed.count {
                            for (header, state) in zip(observed, states) {
                                try check()
                                let stack = AXValueExtractors.extractTrackStackState(from: header, runtime: logic.ax,
                                    observingChildren: { exposure?.observeDisclosureChildren(header: header, children: $0, selected: $1) })
                                exposure?.observeStackState(header: header, isStackHeader: stack.isStackHeader, collapsed: stack.collapsed)
                                if stack.isStackHeader != state.isStackHeader || stack.collapsed != state.stackCollapsed {
                                    sameStackExposure = false
                                }
                                if Self.readTrackHideButton(header, in: window, runtime: logic, exposure: exposure) != state.hideButtonReadback {
                                    sameStackExposure = false
                                }
                            }
                        } else { sameStackExposure = false }
                    } else { sameStackExposure = false }
                    try check()
                }
                // Both passes copy identity before reading their rows. Corroborate it
                // after the final census, so a same-window project switch during a
                // deciding value read cannot certify the earlier document's rows.
                try check()
                let finalTitle = AXHelpers.getTitle(window, runtime: logic.ax)
                let finalHiddenView = wantsTracks ? readHiddenView(currentHeaders, in: window) : nil
                let finalSinglePageEnd = wantsTracks ? try readSinglePageEnd(currentHeaders, tracks: after.tracks,
                    hiddenView: finalHiddenView, in: window) : nil
                let decidingHiddenView = wantsTracks ? readHiddenView(currentHeaders, in: window) : nil
                let finalSelectedTracks = wantsTracks ? try readSelectedTracks(currentHeaders, states: after.tracks, in: window) : nil
                let finalPresentation = sharedRead && after.mixerBinding != nil
                    ? try AXLogicProElements.mixerPresentationRead(binding: after.mixerBinding!, runtime: logic.ax, checking: checkAXRead) : nil
                let savedOrderMatches: Bool
                if let saved, let states = after.tracks, let headers = currentHeaders,
                   let metadata,
                   let unique = AXLogicProElements.uniqueTrackHeaderRail(in: window, runtime: logic),
                   SavedTrackRail.holds(headers, on: unique, ax: logic.ax), headers.count == states.count {
                    var exact = true
                    for (header, state) in zip(headers, states) {
                        try checkAXRead()
                        let stack = AXValueExtractors.extractTrackStackState(from: header, runtime: logic.ax)
                        guard stack.isStackHeader == state.isStackHeader, stack.collapsed == state.stackCollapsed,
                              state.hideButtonReadback != true,
                              case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(from: header, runtime: logic.ax),
                              name.utf8.elementsEqual(state.name.utf8) else { exact = false; break }
                    }
                    savedOrderMatches = exact && SavedTrackRail.holds(headers, on: unique, ax: logic.ax)
                        && fileReader.mtime(metadata.bundlePath.appendingPathComponent("Alternatives/000/MetaData.plist")) == metadata.metadataMTime
                        && saved.confirms(states.map(\.name), window: window, ax: logic.ax, reader: fileReader)
                } else { savedOrderMatches = false }
                let dirty = wantsTracks && !savedOrderMatches && finalSinglePageEnd == nil
                    && SavedTrackRail.edited(window, logic.ax) == true
                try check()
                let finalDocument: String?
                let finalDocumentReadable: Bool
                switch AXLogicProElements.projectPickerDocumentRead(window, runtime: logic) {
                case .success(let value): finalDocument = value; finalDocumentReadable = true
                case .failure: finalDocument = nil; finalDocumentReadable = false
                }
                try check()
                // A terminated acquisition cannot regain row authority merely because
                // its two later censuses agree. View-only cleanup is independent.
                let stripOwnersStable = zip(before.strips ?? [], after.strips ?? []).allSatisfy {
                        switch ($0.physicalBinding, $1.physicalBinding) {
                        case (nil, nil): return true
                        case (.some(let a), .some(let b)): return a.matches(b)
                        default: return false
                        }
                    }
                let trackValuesStable = sameValues(beforeTracks, afterTracks)
                let stripValuesStable = sameValues(beforeStrips, afterStrips)
                let stabilityChecks: [(String, Bool)] = [
                    ("acquisition", exposure?.hasEnded != true),
                    ("window", sameWindow),
                    ("scope_readable", before.title != nil && before.documentReadable
                        && after.documentReadable && finalDocumentReadable),
                    ("before_after_scope", sameBytes(before.title, after.title)
                        && sameBytes(before.document, after.document)),
                    ("final_scope", sameBytes(after.title, finalTitle)
                        && sameBytes(after.document, finalDocument)),
                    ("headers", sameRows(before.headers, after.headers)),
                    ("hidden_before_after", sameHiddenView(before.hiddenView, after.hiddenView)),
                    ("hidden_after_final", sameHiddenView(after.hiddenView, finalHiddenView)),
                    ("hidden_final_deciding", sameHiddenView(finalHiddenView, decidingHiddenView)),
                    ("selected_before_after", sameSelectedTracks(before.selectedTracks, after.selectedTracks)),
                    ("selected_after_final", sameSelectedTracks(after.selectedTracks, finalSelectedTracks)),
                    ("final_header_state", !wantsTracks || after.tracks == nil
                        || (sameRows(after.headers, currentHeaders) && sameStackExposure)),
                    ("mixer", !wantsStrips
                        || sameElements(before.mixer.map { [$0] }, after.mixer.map { [$0] })),
                    ("strips", sameElements(before.stripElements, after.stripElements)),
                    ("presentation_elements", sameElements(before.presentation?.elements, after.presentation?.elements)),
                    ("presentation", before.presentation?.presentation == after.presentation?.presentation),
                    ("shared_presentation", !sharedRead
                        || (sameElements(after.presentation?.elements, finalPresentation?.elements)
                            && after.presentation?.presentation == finalPresentation?.presentation)),
                    ("track_identity", before.tracks?.map(\.liveIdentityBacked) == after.tracks?.map(\.liveIdentityBacked)),
                    ("track_selection", before.tracks?.map(\.selectionReadback) == after.tracks?.map(\.selectionReadback)),
                    ("track_hide", before.tracks?.map(\.hideButtonReadback) == after.tracks?.map(\.hideButtonReadback)),
                    ("strip_owners", stripOwnersStable),
                    ("track_values", trackValuesStable),
                    ("strip_values", stripValuesStable),
                ]
                let stable = stabilityChecks.allSatisfy { $0.1 }
                if !stable {
                    func changedFields<T: Encodable>(_ earlier: [T]?, _ later: [T]?) -> String {
                        guard let earlier, let later else { return "presence" }
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys]
                        var changes: [String] = []
                        if earlier.count != later.count { changes.append("count:\(earlier.count)/\(later.count)") }
                        for (index, pair) in zip(earlier, later).enumerated() where changes.count < 8 {
                            guard let oldData = try? encoder.encode(pair.0),
                                  let newData = try? encoder.encode(pair.1), oldData != newData,
                                  let old = try? JSONSerialization.jsonObject(with: oldData) as? [String: Any],
                                  let new = try? JSONSerialization.jsonObject(with: newData) as? [String: Any]
                            else { continue }
                            let keys = Set(old.keys).union(new.keys).filter {
                                (old[$0] as? NSObject)?.isEqual(new[$0]) != true
                            }.sorted()
                            changes.append("\(index):\(keys.joined(separator: ","))")
                        }
                        return changes.joined(separator: ";")
                    }
                    let failed = stabilityChecks.filter { !$0.1 }.map(\.0).joined(separator: ",")
                    Log.info("Fresh population bookend refused: checks=\(failed),tracks=\(changedFields(beforeTracks, afterTracks)),strips=\(changedFields(beforeStrips, afterStrips))", subsystem: "ax")
                }
                let project = before.title.map {
                    ProjectInfo(name: Self.projectName(fromWindowTitle: $0), filePath: path, source: "ax_request_read")
                }
                let mixerStable = before.mixerVisible == after.mixerVisible
                    && sameElements(before.mixer.map { [$0] }, after.mixer.map { [$0] })
                    && sameElements(before.mixerOwners, after.mixerOwners)
                let transportStable = sameElements(before.transport.map { [$0.controlBar, $0.play, $0.record] },
                    after.transport.map { [$0.controlBar, $0.play, $0.record] })
                    && before.transport?.isPlaying == after.transport?.isPlaying
                    && before.transport?.isRecording == after.transport?.isRecording
                let pageHeld = stable && before.singlePageEnd?.matches(after.singlePageEnd) == true
                    && after.singlePageEnd?.matches(finalSinglePageEnd) == true
                let endSource = pageHeld ? "ax_all_shown_single_page"
                    : (savedOrderMatches ? SavedTrackRail.source : nil)
                let trackGap: SavedTrackRail.Gap?
                if !stable || !wantsTracks || request.scope != .wholeProject || endSource != nil { trackGap = nil }
                else if before.tracks?.contains(where: { $0.stackCollapsed == true }) == true { trackGap = .closedStack }
                else if before.hiddenView?.shown == false || before.tracks?.contains(where: { $0.hideButtonReadback == true }) == true {
                    trackGap = .hidden
                } else if path == nil || dirty { trackGap = .save }
                else if before.tracks?.contains(where: { $0.isStackHeader == true }) == true { trackGap = .flat }
                else { trackGap = .order }
                // The rows of the later reading, when Logic replaced those of the earlier one: a dead row binds nothing.
                let replaced = !sameElements(before.headers, after.headers)
                var candidate = SessionPopulationObservation.FreshPopulation(
                    project: project, tracks: sharedRead || replaced ? afterTracks : beforeTracks, strips: sharedRead ? afterStrips : beforeStrips,
                    fileTrackCount: metadata?.trackCount, beganAt: beganAt, endedAt: Date(), stable: stable,
                    mixerPresentation: before.presentation?.presentation,
                    presentationObservation: .init(mixerVisible: mixerStable ? before.mixerVisible : nil,
                        isPlaying: transportStable ? before.transport?.isPlaying : nil,
                        isRecording: transportStable ? before.transport?.isRecording : nil,
                        uiLocale: sameBytes(before.uiLocale, after.uiLocale) ? before.uiLocale : nil),
                    hostObservation: stable && before.hostObservation == after.hostObservation ? before.hostObservation : nil,
                    presentationBinding: stable && mixerStable && transportStable && path != nil && before.title != nil && before.document != nil
                        ? .init(window: window, title: before.title!, document: before.document!,
                            mixer: before.mixer, transport: before.transport, runtime: logic,
                            uiLocale: sameBytes(before.uiLocale, after.uiLocale) ? before.uiLocale : nil,
                            mixerOwners: before.mixerOwners) : nil,
                    hiddenTracksShown: stable ? before.hiddenView?.shown : nil,
                    populationEndSource: stable ? endSource : nil,
                    savedDepths: stable && savedOrderMatches ? saved?.depths : nil,
                    savedArrangeTypes: stable && savedOrderMatches ? saved?.types : nil,
                    savedArrangeDigest: stable && savedOrderMatches ? saved?.sourceDigest : nil,
                    audioOrder: stable && savedOrderMatches && saved?.audioOrder == true,
                    organizeEvidence: stable && savedOrderMatches ? saved?.evidence : nil, trackGap: trackGap,
                    selectedTrackMembershipObserved: stable && before.selectedTracks != nil
                )
                if wantsTracks, candidate.tracks == nil { candidate.trackReadFailure = trackFailure }
                return candidate
            }
            if let preparingBookend, first.hiddenTracksShown == true,
               first.mixerPresentation?.mode == "all", first.mixerPresentation?.typeFilters.count == 8,
               first.mixerPresentation?.typeFilters.values.allSatisfy({ $0 == true }) == true,
               let tracks = first.tracks, !tracks.isEmpty, tracks.allSatisfy({ $0.isStackHeader == false }),
               let strips = first.strips, !strips.isEmpty, strips.allSatisfy({ $0.physicalBinding != nil }),
               tracks.allSatisfy({ $0.physicalBinding != nil }) {
                // A track and return can share a label. Finish both reads first so
                // completeReport can challenge each matching strip from a stable baseline.
                let labels = Dictionary(grouping: strips.compactMap(\.name), by: { $0 })
                let sharedCandidate = Dictionary(grouping: tracks, by: \.name).contains { name, owners in
                    owners.count > 1 && labels[name]?.count == 1
                }
                if !request.inspectionReport || (!sharedCandidate && tracks.allSatisfy({ (labels[$0.name]?.count ?? 0) < 2 })) {
                    preparingBookend(firstReadStarted.duration(to: .now), finishBookend)
                    return first
                }
            }
            let candidate = try finishBookend(false)
            if candidate.stable { return candidate }
            last = candidate
        }
        try check()
        // Three attempts are the existing contract, not evidence of atomic host state.
        return last
    }

    /// #1079: `readTrackStates` for the background poll, which stops before the next header once
    /// `stop` answers true (`AccessibilityChannel.Runtime.trackStatesStopping`).
    nonisolated func readTrackStates(
        stoppingWhen stop: @escaping @Sendable () -> Bool
    ) async -> RailRead {
        await admitted { $0.readTrackStatesAdmitted(stoppingWhen: stop) }
    }

    private func readTrackStatesAdmitted(
        stoppingWhen stop: @escaping @Sendable () -> Bool
    ) -> RailRead {
        let token = occupancy.enter("track.read_track_states")
        defer { occupancy.exit(token) }
        return runtime.trackStatesStopping(stop)
    }

    func start() async throws {
        // Verify AX trust. If not trusted, the process needs to be added to
        // System Preferences > Privacy & Security > Accessibility.
        let trusted = runtime.isTrusted()
        guard trusted else {
            throw AccessibilityError.notTrusted
        }
        guard runtime.isLogicProRunning() else {
            Log.warn("Logic Pro not running at AX channel start", subsystem: "ax")
            return
        }
        Log.info("Accessibility channel started", subsystem: "ax")
    }

    func stop() async {
        Log.info("Accessibility channel stopped", subsystem: "ax")
    }

    private func regionEdit(_ command: RegionEditCommand) async -> ChannelResult {
        let live = ProcessUtils.Runtime.production
        return await Self.runRegionEdit(
            command, runtime: runtime.logicRuntime,
            processRuntime: .init(logicProPID: live.logicProPID, fallbackLogicProPID: live.fallbackLogicProPID,
                                  logicProRunning: live.logicProRunning, activateLogicPro: runtime.activateLogicPro,
                                  logicIsFrontmost: { ProcessUtils.logicIsTheFocusedApplication() }, logicProBundleURL: live.logicProBundleURL),
            regionClipboard: regionClipboard)
    }

    nonisolated func execute(operation: String, params: [String: String]) async -> ChannelResult {
        if let cancelled = Self.transportReadCancellation(operation: operation) { return cancelled }
        guard runtime.isLogicProRunning() else {
            return .error("Logic Pro is not running")
        }
        // library.resolve_path reads only the cached scan trees, so it is
        // answered without entering the actor. All AX reads and mutations stay
        // in executeIsolated below.
        if operation == "library.resolve_path" {
            let scans = libraryScans.snapshot
            return AccessibilityChannel.resolveLibraryPath(
                params: params,
                lastPanelScan: scans.lastPanelScan,
                lastDiskScan: scans.lastDiskScan,
                lastScan: scans.lastScan,
                lastScanSource: scans.lastScanSource
            )
        }
        // #1565: a timed read records this request for the actor by identity; the actor-side entry
        // records when that same request got in.
        let waitID = ReadTimeline.current?.beginWait(operation, on: occupancy)
        return await admitted { await $0.executeIsolatedTimed(operation: operation, params: params, waitID: waitID) }
    }

    nonisolated var selectionRuntime: AXLogicProElements.Runtime? {
        guardsControlWrites ? runtime.logicRuntime : nil
    }

    nonisolated func protectSurfaceChain(_ field: ControlSelection.Field, operation: String, params: [String: String],
                                         write: @escaping @Sendable () async -> ChannelResult) async -> ChannelResult {
        await admitted { actor in
            // Fixed-strip writes never press Select. Keep the original AX group
            // isolation without requiring a second, unrelated view to be visible.
            guard field == .volume || field == .pan || field == .sendLevel else {
                return await ControlSelection.protect(field, params: params, runtime: actor.runtime.logicRuntime,
                    surface: true, operation: operation, isolation: actor, write: write)
            }
            return await ControlSelection.protect(field, params: params, runtime: actor.runtime.logicRuntime,
                                                  surface: false, operation: operation, isolation: actor) {
                await ControlSelection.$covered.withValue(field) { await write() }
            }
        }
    }

    /// The actor entry every routed operation takes: records the holding (#1565) around the work.
    private func executeIsolatedTimed(operation: String, params: [String: String], waitID: Int?) async -> ChannelResult {
        ReadTimeline.current?.acquired(waitID)
        let token = occupancy.enter(operation)
        defer { occupancy.exit(token) }
        // Cancellation can arrive while this read is waiting for the serial AX actor.
        if let cancelled = Self.transportReadCancellation(operation: operation) { return cancelled }
        let watch = runtime.observesWriteEffects && PopupWatch.covers(operation) ? PopupWatch(runtime.logicRuntime) : nil
        var result: ChannelResult
        // Automation and Aux acquire their targets inside their own Mixer loans.
        if guardsControlWrites, let field = ControlSelection.fields[operation], ControlSelection.covered != field,
           field != .automation, field != .aux {
            result = await ControlSelection.protect(field, params: params, runtime: runtime.logicRuntime, operation: operation) {
                await self.executeIsolated(operation: operation, params: params)
            }
            // A refusal of the guard keeps the form these commands promise for their own answers.
            if operation.hasPrefix("plugin."), operation.hasSuffix("_verified"),
               var body = decodedJSONObject(result.message), body["hc_schema"] == nil {
                body["hc_schema"] = HonestContract.schemaVersionV2
                body["operation"] = "logic_plugins." + operation.dropFirst("plugin.".count)
                result = result.with(message: HonestContract.jsonString(body))
            }
        } else {
            result = await executeIsolated(operation: operation, params: params)
        }
        if let watch { result = watch.finishing(result, runtime: runtime.logicRuntime) }
        ReadTimeline.mark("ax_operation_done:\(operation)")
        if let cancelled = Self.transportReadCancellation(operation: operation) { return cancelled }
        return result
    }

    // These reads are optional evidence only. A mock channel without an AX
    // runtime must never consult the live process.
    nonisolated func observedRegions() async -> ObservedRegions? {
        await admitted { $0.observedRegionsAdmitted() }
    }

    private func observedRegionsAdmitted() -> ObservedRegions? {
        guard runtime.observesWriteEffects, runtime.isLogicProRunning(),
              Self.textEditorFocusedRefusal(runtime: runtime.logicRuntime) == nil else { return nil }
        return ObservedRegions(runtime: runtime.logicRuntime)
    }

    struct PluginSelection {
        let document: String
        let selected: [Int]

        func reportingChange(to after: PluginSelection?, in result: ChannelResult) -> ChannelResult {
            guard let after, document.utf8.elementsEqual(after.document.utf8),
                  selected != after.selected else { return result }
            let change = ["before": selected, "after": after.selected]
            return result.with(message: HonestContract.addExtras(["observed_track_selection": change], into: result.message))
        }
    }

    private func pluginSelection() -> PluginSelection? {
        let logic = runtime.logicRuntime
        guard runtime.observesWriteEffects, runtime.isLogicProRunning(),
              let window = AXLogicProElements.mainWindow(runtime: logic),
              case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
              !document.isEmpty, let rows = ToggleSelection(runtime: logic),
              let current = AXLogicProElements.mainWindow(runtime: logic), CFEqual(window, current) else { return nil }
        return PluginSelection(document: document, selected: rows.selected.indices.filter { rows.selected[$0] })
    }

    struct ObservedArm: Sendable {
        let document: String
        let index: Int
        let armed: Bool
    }

    enum ArmRead: Sendable {
        case observed(ObservedArm)
        case unavailable(String)
    }

    static func headerArm(_ header: AXUIElement, document: String, index: Int, ax: AXHelpers.Runtime) -> ArmRead {
        guard case .success(let controls) = AXHelpers.childrenResult(header, runtime: ax) else {
            return .unavailable("header_children")
        }
        // The header exposes Record Enable directly. A nested transport
        // control or a checkbox with a mixed value is not evidence.
        let matches = controls.filter {
            guard AXHelpers.getRole($0, runtime: ax) == kAXCheckBoxRole as String,
                  let description = AXHelpers.getDescription($0, runtime: ax) else { return false }
            return UIFlow.arm.matches(description, mode: .exact)
                || AXLocalePolicy.trackRecordEnableRecording.matches(description, mode: .exact)
                || AXLocalePolicy.trackRecordButton.matches(description, mode: .exact)
        }
        guard matches.count == 1 else { return .unavailable(matches.isEmpty ? "checkbox_missing" : "checkbox_ambiguous") }
        guard let armed = AXValueExtractors.extractButtonState(matches[0], runtime: ax) else {
            return .unavailable("checkbox_value")
        }
        return .observed(ObservedArm(document: document, index: index, armed: armed))
    }

    // The mutation gate serializes seeks. Keep the actual project window from
    // before submission, including when the project has unsaved recordings.
    private var gotoWindow: AXUIElement?

    nonisolated func gotoPlaybackEvidence() async -> GotoPlaybackEvidence {
        await admitted { $0.gotoPlaybackEvidenceAdmitted() }
    }

    private func gotoPlaybackEvidenceAdmitted() -> GotoPlaybackEvidence {
        guard let window = gotoWindow else { return .unavailable("project_unavailable") }
        return Self.gotoPlaybackEvidence(in: window, runtime: runtime.logicRuntime)
    }

    static func gotoPlaybackEvidence(in window: AXUIElement, runtime logic: AXLogicProElements.Runtime) -> GotoPlaybackEvidence {
        let ax = logic.ax
        func blocker() -> String? {
            guard let pid = logic.logicProPID(), logic.focusedApplicationPID() == pid else {
                return "logic_not_frontmost"
            }
            let dialog = AXLogicProElements.dialogPresenceReason(runtime: logic)
            if dialog.isBlocked { return dialog.namesAnActualDialog ? "dialog_present" : dialog.rawValue }
            guard let current = AXLogicProElements.mainWindow(runtime: logic) else { return "project_unavailable" }
            return CFEqual(current, window) ? nil : "project_changed"
        }
        if let reason = blocker() { return .unavailable(reason) }

        // The position field's ranges give the carries. In Beats & Project
        // the LCD also shows the current meter as a single numerator/denominator.
        let sliders = AXLogicProElements.playheadPositionSliders(runtime: logic)
        var maxima = sliders.map { slider -> Int? in
            guard let max: NSNumber = AXHelpers.getAttribute(slider, "AXMaxValue", runtime: ax),
                  let value = Int(exactly: max.doubleValue), value > 0 else { return nil }
            return value
        }
        if maxima.count >= 2, let bar = AXLogicProElements.getControlBar(runtime: logic) {
            let meters = AXHelpers.findAllDescendants(of: bar, role: kAXPopUpButtonRole,
                maxDepth: 8, runtime: ax).compactMap { item -> Int? in
                guard let value: String = AXHelpers.getAttribute(item, "AXValue", runtime: ax) else { return nil }
                let pair = value.split(separator: "/", omittingEmptySubsequences: false)
                guard pair.count == 2, let beats = Int(pair[0]), beats > 0,
                      let unit = Int(pair[1]), unit > 0 else { return nil }
                return beats
            }
            if meters.count == 1 { maxima[1] = meters[0] }
            if meters.count > 1 { maxima[1] = nil }
        }
        if let reason = blocker() { return .unavailable(reason) }
        return .observed(maxima: maxima)
    }

    nonisolated func observedArm() async -> ArmRead {
        await admitted { $0.observedArmAdmitted() }
    }

    private func observedArmAdmitted() -> ArmRead {
        let logic = runtime.logicRuntime
        guard runtime.observesWriteEffects, runtime.isLogicProRunning() else { return .unavailable("observer") }
        guard let window = AXLogicProElements.mainWindow(runtime: logic) else { return .unavailable("window") }
        guard case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: logic),
              !document.isEmpty else { return .unavailable("document") }
        guard let rows = ToggleSelection(runtime: logic) else { return .unavailable("headers_or_selection") }
        guard rows.selected.filter({ $0 }).count == 1, let index = rows.selected.firstIndex(of: true) else {
            return .unavailable("selection_not_exclusive")
        }
        return Self.headerArm(rows.headers[index], document: document, index: index, ax: logic.ax)
    }

    static func performTrackWrite(operation: String, params: [String: String], runtime: Runtime) async -> ChannelResult {
        func write() async -> ChannelResult {
            switch operation {
            case "track.set_mute": return runtime.setTrackToggle(params, UIFlow.mute.canonical)
            case "track.set_solo": return runtime.setTrackToggle(params, UIFlow.solo.canonical)
            case "track.set_arm": return runtime.setTrackToggle(params, AXLocalePolicy.trackRecordButton.canonical)
            case "track.set_automation":
                if ControlSelection.covered == .automation {
                    return await setAutomationMode(params: params, runtime: runtime.logicRuntime)
                }
                // Observe the selection inside the Mixer loan, before opening the mode menu.
                return await ControlSelection.protect(.automation, params: params, runtime: runtime.logicRuntime) {
                    await setAutomationMode(params: params, runtime: runtime.logicRuntime)
                }
            default:
                return await trackStack(params: params, runtime: runtime.logicRuntime, rename: { index, name in
                    let selected = await ControlSelection.$selectingForRename.withValue(true) {
                        await runtime.selectTrack(["index": String(index)])
                    }
                    guard channelResultIsVerified(selected) else { return false }
                    return ControlSelection.$pressedTrack.withValue(index) {
                        channelResultIsVerified(runtime.renameTrack(["index": String(index), "name": name]))
                    }
                })
            }
        }
        let logic = runtime.logicRuntime
        if runtime.observesWriteEffects, let field = ControlSelection.fields[operation], field.toggle,
           let index = params["index"].flatMap(Int.init) {
            // The focus is the first reading of all. A process that does not read is refused here;
            // asked for its version first, it passed as an older Logic and the button was pressed.
            if let refusal = toggleFocusRefusal(runtime: logic) {
                return .error(HonestContract.encodeStateC(error: refusal.error, hint: refusal.hint, extras: refusal.extras))
            }
            if logic.usesMixerSelection {
                return await TrackRailSession.$selection.withValue(TrackRailSession.selection ?? TrackRailSession()) {
                    await trackMixerWrite(operation: operation, runtime: logic, controlLoan: true) {
                        guard let pair = ControlSelection.Pairing(logic, index) else { return ControlSelection.unreadable(index) }
                        return await pair.toggle(field, params, runtime)
                    }
                }
            }
        }
        if ControlSelection.covered == .automation && operation == "track.set_automation" { return await write() }
        if ["track.set_arm", "track.set_mute", "track.set_solo"].contains(operation) {
            if ControlSelection.backgroundTrackWrite(runtime.logicRuntime) {
                if textEditorFocusedRefusal(runtime: runtime.logicRuntime) != nil { return await write() }
                let result = await trackMixerWrite(operation: operation, runtime: runtime.logicRuntime,
                    controlLoan: true) { await write() }
                guard HonestContract.stateCErrorCode(result.message) == "element_not_found",
                      decodedJSONObject(result.message)?["write_attempted"] as? Bool == false else { return result }
                let header = await write()
                return header.with(message: HonestContract.addExtras(
                    ["mixer_unread": "Mixer could not be shown with readable strips"], into: header.message))
            }
            // Most toggles need no Mixer. Borrow it only when the track could not be selected alone,
            // a refusal that always comes before the key.
            let first = await write()
            guard !ControlSelection.directedToggle, !first.isSuccess,
                  decodedJSONObject(first.message)?["selection_error"] as? String == "selection_not_exclusive"
            else { return first }
            func stopped(_ reason: String) -> ChannelResult {
                Log.info("Toggle selection fallback stopped at \(reason)", subsystem: "ax")
                return first
            }
            guard textEditorFocusedRefusal(runtime: runtime.logicRuntime) == nil else { return stopped("editor focus") }
            guard ControlSelection.toggleOrigin?.sameRows(checkSelection: true) != false else { return stopped("original rows or selection") }
            guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime.logicRuntime)
            else { return stopped("arrange window") }
            switch AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime.logicRuntime) {
            case .found: return stopped("Mixer present")
            case .childrenUnread: return stopped("Mixer children unread")
            case .notFound: break
            }
            if let router = ControlSelection.toggleRouter, let index = params["index"].flatMap(Int.init),
               let prior = ControlSelection.toggleOrigin?.rail ?? ToggleSelection(runtime: runtime.logicRuntime),
               prior.headers.indices.contains(index),
               let original = prior.selected.firstIndex(of: true), prior.selected.lastIndex(of: true) == original {
                func select(_ row: Int) async -> ChannelResult {
                    await router.route(operation: "track.select", params: ["index": String(row)])
                }
                if original != index { ControlSelection.regions?.capture(runtime.logicRuntime) }
                let selected = await select(index)
                let temporary = prior.headers.indices.map { $0 == index }
                guard channelResultIsVerified(selected) else { return stopped("track.select verification") }
                guard prior.current(runtime: runtime.logicRuntime) == temporary else { return stopped("selection after track.select") }
                let result = await ControlSelection.$pressedTrack.withValue(index) { await write() }
                guard original != index else { return result }
                var restored = false
                if prior.current(runtime: runtime.logicRuntime) == temporary,
                   textEditorFocusedRefusal(runtime: runtime.logicRuntime) == nil {
                    restored = channelResultIsVerified(await select(original))
                }
                return result.with(message: MCUChannel.withProbeSelection(result.message,
                    probeExtras: ["selection_before": original, "selection_restored": restored], restored: restored))
            }
            let second = await trackMixerWrite(operation: operation, runtime: runtime.logicRuntime) {
                // Rebind the guard inside the loan. The hidden Mixer may hold
                // an Undo group even when the rail was already a singleton.
                guard runtime.observesWriteEffects else { return await write() }
                guard let field = ControlSelection.fields[operation],
                      ControlSelection.Mixer.read(runtime.logicRuntime) != nil else { return stopped("borrowed Mixer read") }
                return await ControlSelection.protect(field, params: params, runtime: runtime.logicRuntime,
                                                      operation: operation, write: write)
            }
            return HonestContract.stateCErrorCode(second.message) == "element_not_found" ? stopped("Mixer element lookup") : second
        }
        if operation == "track.stack" && params["action"] != "create" {
            return await write()
        }
        return await trackMixerWrite(operation: operation, runtime: runtime.logicRuntime, write: write)
    }

    // A report can nominate a physical target. Before routing, challenge that
    // exact child (or return to it from a different, exclusively selected header).
    // The challenge uses Accessibility selection only, so another app may stay in front.
    static func proveMixerTarget(_ pair: HeldSelectionAssociation.Pair,
                                 runtime: AXLogicProElements.Runtime, referencedSend: Bool = false) async
        -> (pair: HeldSelectionAssociation.Pair?, effects: SessionPopulationObservation.UIEffects) {
        var entry = SessionPopulationObservation.UIEffects()
        func refused(_ reason: String) -> (HeldSelectionAssociation.Pair?, SessionPopulationObservation.UIEffects) {
            var effects = entry
            effects.reason = reason
            return (nil, effects)
        }
        guard let held = HeldSelectionAssociation.enteringSelection(window: pair.strip.window, logic: runtime,
            expectedProject: nil, requiresProjectReference: false, retainedMixerSource: pair.strip,
            mayMove: { OperationTraceContext.canPrepareMenu }, effects: &entry)
        else { return refused("track_mixer_view_not_held") }
        guard let i = pair.track.currentIndex(in: held), let j = pair.strip.currentIndex(in: held)
        else { return refused("target_not_in_view") }
        guard case .observed(let child) = AXMixerStripBinding.selectedChildRead(of: held.mixer,
                census: held.strips, runtime: runtime.ax, permittingRead: { held.permitsRead() })
        else { return refused("mixer_selection_unreadable") }
        guard CFEqual(child, pair.strip.strip) == (i == held.originalIndex)
        else { return refused("mixer_and_track_selection_differ") }
        guard OperationTraceContext.canPrepareMenu else { return refused("operation_ended") }
        var names: [String] = [], labels: [String] = []
        for header in held.headers {
            guard case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax),
                  !name.isEmpty else { return refused("track_name_unreadable") }
            names.append(name)
        }
        for strip in held.strips {
            guard case .success(let label?) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: runtime.ax)
            else { return refused("strip_name_unreadable") }
            labels.append(label)
        }
        let original = names[held.originalIndex]
        guard let start = held.strips.firstIndex(where: { CFEqual($0, child) }) else {
            return refused("mixer_selection_unreadable")
        }
        // A different selected track may use its own name on a shared channel.
        // Its header and child are a restoration duty only. Require the actual
        // inverse at their respective census positions before accepting the target.
        let differentLabel = !labels[start].utf8.elementsEqual(original.utf8)
        if differentLabel {
            guard referencedSend, i != held.originalIndex else { return refused("selected_strip_name_differs") }
        } else if names.filter({ $0 == original }).count != 1 && labels.filter({ $0 == original }).count <= 1 {
            return refused("selected_strip_name_differs")
        }
        var candidates: [Int: Set<Int>] = [:]
        var fallback = Set<Int>()
        if i != held.originalIndex { candidates[j] = [i] }
        else {
            for slot in labels.indices where slot != j {
                let owners = Set(names.indices.filter { $0 != i && names[$0].utf8.elementsEqual(labels[slot].utf8) })
                guard !owners.isEmpty else { continue }
                candidates[slot] = owners
                if owners.count != 1 || labels.filter({ $0 == labels[slot] }).count != 1 { fallback.insert(slot) }
            }
        }
        let regions = ControlSelection.RegionLoan()
        guard !candidates.isEmpty else { return refused("no_other_strip_to_compare") }
        guard regions.observe(runtime)?.document == held.document,
              case .observed(let current) = AXMixerStripBinding.selectedChildRead(of: held.mixer,
                census: held.strips, runtime: runtime.ax, permittingRead: { held.permitsRead() }),
              CFEqual(current, child), held.permitsRead(), OperationTraceContext.canPrepareMenu else { return refused("region_selection_or_mixer_changed") }
        regions.capture(runtime)
        let cancelled = SagaAbandonFlag()
        let plan = candidates, deferred = fallback
        // The setter can move Logic synchronously. Fence each forward setter
        // against the parent, but let its landing and inverse finish under the gate.
        held.permitsForwardProof = { !cancelled.value && OperationTraceContext.canPrepareMenu }
        OperationTraceContext.current?.reserveMenuCleanup?()
        var result: (HeldSelectionAssociation.Pair?, SessionPopulationObservation.UIEffects) = await withTaskCancellationHandler {
            await OwnedTrackStackObservationNavigation.duringInterruptedInverse {
                await OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                    let pairs = await held.observe(referenceIsCurrent: {
                        (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                    }, stoppingWhen: { false }, allHeldHeaders: true, reportCandidates: plan, inversePeers: deferred)
                    var effects = held.effects
                    if effects.navigationPerformed {
                        guard effects.restoration == "restored", held.permitsRead(),
                              (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                              !regions.finish().values.contains(false), regions.selectionMatchesStrictRead(),
                              held.permitsRead() else {
                            effects.restoration = "not_restored"
                            effects.reason = effects.reason ?? "selection_restoration_unverified"
                            return (Optional<HeldSelectionAssociation.Pair>.none, effects)
                        }
                    }
                    if differentLabel, !pairs.contains(where: {
                        CFEqual($0.track.header, held.headers[held.originalIndex]) && CFEqual($0.strip.strip, held.strips[start])
                    }) {
                        effects.reason = effects.reason ?? "selected_pair_unverified"
                        return (Optional<HeldSelectionAssociation.Pair>.none, effects)
                    }
                    let match = pairs.first { $0.track.matches(pair.track) && $0.strip.matches(pair.strip) }
                    return (match, effects)
                }
            }
        } onCancel: { cancelled.set(true) }
        result.1.attempted += entry.attempted
        result.1.changed += entry.changed
        result.1.navigationPerformed = result.1.navigationPerformed || entry.navigationPerformed
        guard OperationTraceContext.canPrepareMenu, result.1.reason == nil, result.1.restoration == "restored",
              pair.track.currentIndex(in: held) == i, pair.strip.currentIndex(in: held) == j,
              held.permitsRead() else { return (nil, result.1) }
        return result
    }

    static func reportingMixerFocus(_ proof: SessionPopulationObservation.UIEffects, in result: ChannelResult) -> ChannelResult {
        guard proof.attempted.contains("mixer_focus_reacquisition"),
              var body = decodedJSONObject(result.message) else { return result }
        var effects = body["ui_effects"] as? [String: Any] ?? ["restoration": proof.restoration]
        effects["navigation_performed"] = true
        for (key, names) in [("attempted", proof.attempted), ("changed", proof.changed)] {
            let existing = effects[key] as? [String] ?? []
            effects[key] = names.filter { !existing.contains($0) } + existing
        }
        body["ui_effects"] = effects
        return result.with(message: HonestContract.jsonString(body))
    }

    private func executeIsolated(operation: String, params: [String: String]) async -> ChannelResult {
        if operation.hasPrefix("mixer.set_"), let pair = AXMixerStripBinding.outputAssociation,
           ["held_name_order", "held_shared_channel", "held_unique_order_selected_child"].contains(pair.source) {
            guard AXMixerStripBinding.current?.matches(pair.strip) == true else {
                return .error(HonestContract.encodeStateC(error: .staleSnapshot, hint: "The physical strip changed.",
                    extras: ["operation": operation, "write_attempted": false]))
            }
            let proof = await Self.proveMixerTarget(pair, runtime: runtime.logicRuntime,
                referencedSend: operation.hasPrefix("mixer.set_send_"))
            guard let proven = proof.pair, OperationTraceContext.canPrepareMenu else {
                let effects = proof.effects
                return .error(HonestContract.encodeStateC(error: OperationTraceContext.canPrepareMenu
                    ? .staleSnapshot : OperationTraceContext.menuChoiceError,
                    hint: ["selected_strip_name_differs", "selected_pair_unverified"].contains(effects.reason ?? "")
                        ? "Select one track with its own channel and matching Mixer name, then run inspect_session for a fresh target_ref and retry."
                        : "Stopped before routing. Check the Mixer selection and restoration receipt.",
                    extras: ["operation": operation, "write_attempted": false,
                        "safe_to_retry": effects.restoration != "not_restored",
                        "ui_effects": ["navigation_performed": effects.navigationPerformed,
                            "restoration": effects.restoration, "reason": effects.reason as Any? ?? NSNull(),
                            "attempted": effects.attempted, "changed": effects.changed] as [String: Any]]))
            }
            let result = await AXMixerStripBinding.$outputAssociation.withValue(proven) {
                await self.executeBound(operation: operation, params: params)
            }
            return Self.reportingMixerFocus(proof.effects, in: result)
        }
        return await executeBound(operation: operation, params: params)
    }

    private func executeBound(operation: String, params: [String: String]) async -> ChannelResult {
        switch operation {
        // MARK: - Transport reads
        case "transport.get_state":
            return runtime.transportState()
        case "transport.get_tempo":
            return Self.defaultGetObservedTempo(runtime: runtime.logicRuntime)

        // MARK: - Transport mutations
        case "transport.toggle_cycle":
            return runtime.toggleTransportButton(AXLocalePolicy.cycleRangeLabel.canonical)
        case "transport.toggle_metronome":
            return runtime.toggleTransportButton("Metronome")
        case "transport.toggle_count_in":
            return runtime.toggleTransportButton("CountIn")
        case "transport.toggle_autopunch":
            return runtime.toggleTransportButton("AutoPunch")

        case "edit.toggle_step_input":
            return runtime.toggleStepInputKeyboard()

        case "edit.region_tempo":
            return await AccessibilityChannel.regionTempo(params: params, runtime: runtime.logicRuntime)
        case "edit.quantize":
            return await AccessibilityChannel.quantizeSelectedRegions(params: params, runtime: runtime.logicRuntime)

        case "edit.duplicate":
            guard let scope = AccessibilityChannel.DuplicateScope(rawValue: params["scope"] ?? "selection") else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "edit.duplicate 'scope' must be selection or all_regions"
                ))
            }
            if scope == .allRegions {
                let chosen = await regionEdit(.selectAll)
                guard chosen.isSuccess, (try? JSONSerialization.jsonObject(with: Data(chosen.message.utf8)) as? [String: Any])?["state"] as? String == "A" else {
                    return .error(HonestContract.encodeStateC(
                        error: .readbackUnavailable, hint: "edit.duplicate: Select All did not select every region, so nothing was repeated",
                        extras: ["operation": operation, "scope": scope.rawValue, "write_attempted": true]))
                }
            }
            let result = await regionEdit(.duplicate)
            return result.with(message: HonestContract.addExtras(["scope": scope.rawValue], into: result.message))

        case "edit.bounce_in_place":
            return await AccessibilityChannel.bounceRegionsInPlace(runtime: runtime.logicRuntime)

        case "edit.normalize":
            return await AccessibilityChannel.normalizeRegions(runtime: runtime.logicRuntime)

        case "transport.rewind", "transport.fast_forward":
            return await AccessibilityChannel.stepOneBar(forward: operation == "transport.fast_forward", runtime: runtime.logicRuntime)

        case "edit.move_to_focused_track":
            guard let move = RegionMove(params) else {
                return .error(HonestContract.encodeStateC(error: .invalidParams, hint: "\(operation) needs 'from_track', 'region', 'to_track' and 'to_track_name'"))
            }
            return await AccessibilityChannel.runRegionEdit(.moveToFocusedTrack, move: move, runtime: runtime.logicRuntime)
        case "edit.undo", "edit.redo":
            return await AccessibilityChannel.runUndo(redo: operation == "edit.redo", runtime: runtime.logicRuntime)
        case "edit.cut", "edit.copy", "edit.paste", "edit.delete", "edit.select_all", "edit.split", "edit.join":
            return await regionEdit(RegionEditCommand(rawValue: String(operation.dropFirst("edit.".count)))!)

        case "transport.play":
            guard !Task.isCancelled else {
                return .error(HonestContract.encodeStateC(error: .cancelled, hint: "Cancelled before Play.",
                    extras: ["write_attempted": false]))
            }
            return runtime.toggleTransportButton("Play")
        case "transport.stop":
            return runtime.toggleTransportButton("Stop")
        case "transport.pause":
            // Logic's control bar has no pause control, and Stop is not pause: Pause leaves Play on
            // with the playhead held, Stop turns Play off and clears Record. This case used to press
            // Stop, so a pause that fell through to it stopped the transport (#1029 review, R-01).
            // It refuses instead, so no route or caller reaches Stop through "pause".
            return .notSent(HonestContract.encodeStateC(
                error: .notSupported,
                hint: "Logic's control bar has no pause control, and Stop is not pause, so the Accessibility channel sent nothing. Pause is SHIFT + PLAY on the Mackie Control surface.",
                extras: [
                    "operation": "transport.pause",
                    "write_attempted": false,
                    "safe_to_retry": true,
                ]
            ))
        case "transport.record":
            return runtime.toggleTransportButton(AXLocalePolicy.trackRecordButton.canonical)

        case "transport.set_tempo":
            return runtime.setTempo(params)
        case "transport.set_cycle_range":
            return runtime.setCycleRange(params)

        case "transport.goto_position":
            // The Go To Position dialog route needs a live transport read immediately before it, in
            // the same request. Measured 2026-08-17 on Logic 12.3, three samples each way: as the
            // first thing a fresh server process does, the route reports `menu_state:
            // could_not_be_closed` with `menu_actuation_attempted: false` — it never tries, and no
            // menu is open (an external System Events read counts zero). READ THAT FIELD AS IT WAS
            // THEN: `menu_state` was a hardcoded constant on that refusal path until #921, so the
            // 2026-08-17 payload said `could_not_be_closed` whatever the script had observed. What
            // the measurement establishes is the 3/3 → 3/3 pair below, not the menu token. Adding this read turns
            // 3/3 FAIL into 3/3 OK. The same read issued seconds earlier as a separate request does
            // NOT help, so it is the immediacy that matters, not the warmth.
            //
            // It lives HERE rather than in the callers because that is what went wrong: every
            // caller reaching this operation through `TransportDispatcher.handleGotoPosition` was
            // covered by its `liveTransportState` pre-read, and `record_sequence` — the one caller
            // that routes the operation directly — was not, so its mandatory playhead reset failed
            // on every fresh process (#572). A precondition kept in each caller is a precondition
            // one caller will miss.
            //
            // Why the route needs it is NOT established. What is established is the pair above: an
            // in-request read fixes it and an earlier one does not. Do not delete this as a
            // pointless warm-up without reproducing that pair first.
            gotoWindow = runtime.observesWriteEffects ? AXLogicProElements.mainWindow(runtime: runtime.logicRuntime) : nil
            _ = runtime.transportState()
            return await AccessibilityChannel.gotoPositionViaBarSlider(
                params: params, runtime: runtime.logicRuntime,
                activateLogic: runtime.activateLogicPro,
                observeFrontmost: runtime.logicRuntime.observeFrontmost
            )

        case "nav.set_zoom_level":
            return AccessibilityChannel.defaultSetZoomLevel(
                params: params, runtime: runtime.logicRuntime
            )

        case "nav.zoom_to_fit":
            return await AccessibilityChannel.zoomToFit(runtime: runtime.logicRuntime)

        case "view.toggle_library", "view.toggle_inspector", "view.toggle_mixer", "view.toggle_piano_roll",
             "view.toggle_score_editor", "view.toggle_step_editor", "automation.toggle_view":
            return await AccessibilityChannel.toggleView(
                operation, runtime: runtime.logicRuntime, visible: params["visible"].flatMap(Bool.init))

        case "view.set_mixer_visibility":
            return await Self.defaultSetMixerVisibility(params: params, runtime: runtime.logicRuntime)

        // MARK: - Track reads
        case "track.get_tracks":
            // v3.1.8 (Issue #7) — AX-only at the channel layer. The v3.1.5
            // AppleScript-primary fallback was removed because Logic 12.x
            // dropped `tracks` from its scripting dictionary (always
            // returned -2753). The project-file count fallback now lives
            // in `ResourceHandlers.readTracks` where placeholder rows can
            // be emitted to resource consumers without poisoning the
            // shared StateCache.
            return runtime.tracks()
        case "track.get_selected":
            return runtime.selectedTrack()

        // MARK: - Track mutations
        case "track.select":
            return await UndrawnTrackList.$isPermitted.withValue(true) { await runtime.selectTrack(params) }
        case "track.set_mute", "track.set_solo", "track.set_arm", "track.set_automation", "track.stack":
            let runtime = self.runtime
            return await Self.performTrackWrite(operation: operation, params: params, runtime: runtime)

        case "track.set_input_monitoring":
            return Self.defaultSetTrackInputMonitoring(params: params, runtime: runtime.logicRuntime)
        case "track.rename":
            return runtime.renameTrack(params)
        case "mixer.rename_exact":
            // Internal #968 primitive only. A caller must retain physical Mixer
            // custody; no public command, index fallback or new registry is added.
            return Self.renamePhysicalMixerStrip(params: params, runtime: runtime.logicRuntime,
                mouse: runtime.observationMouseRuntime ?? .production, canPostEvents: runtime.canPostEvents)
        case "track.sort_verified":
            return runtime.sortTracks(params)
        case "track.set_color":
            // Explicit State C `not_implemented` so the router's terminal-error gate does not fall
            // back. Measured on Logic 13.0 (7801), 2026-12-11 (#1686): AXPress on a Color-window
            // swatch is accepted and changes nothing (no Undo entry, saved project unchanged), and no
            // element exposes a track colour to read back. See TrackDispatcher.setColorNotExposedReason.
            return .error(HonestContract.encodeStateC(
                error: .notImplemented,
                hint: "Track color has no verified AX write or readback on Logic Pro 13.0: "
                    + TrackDispatcher.setColorNotExposedReason + ". Use Logic Pro UI directly."
            ))

        // MARK: - Library (instrument patch) operations
        case "library.list":
            if axInventoryOperationInProgress {
                return .error("AX inventory operation already in progress")
            }
            axInventoryOperationInProgress = true
            defer { axInventoryOperationInProgress = false }
            return await AccessibilityChannel.listLibrary(
                runtime: runtime.logicRuntime, activate: runtime.activateLogicPro)
        case "library.scan_all":
            // Atomic actor-local ownership covers list plus the disk scan. Each
            // can suspend while observing/opening Logic UI, so no second AX
            // inventory operation may interleave before the first returns.
            if axInventoryOperationInProgress {
                return .error("AX inventory operation already in progress")
            }
            axInventoryOperationInProgress = true
            defer { axInventoryOperationInProgress = false }
            return runDiskScan()
        case "plugin.scan_presets":
            // F2 minimal scan handler — relies on currently-focused plugin window.
            // Full T6 (cache, persistence, axScanInProgress rename, AC-1.5b trackIndex
            // precedence) is follow-up. This handler delivers live menu enumeration.
            if axInventoryOperationInProgress {
                return .error("AX inventory operation already in progress")
            }
            axInventoryOperationInProgress = true
            defer { axInventoryOperationInProgress = false }
            let settleMs = Int(params["submenuOpenDelayMs"] ?? "250") ?? 250
            return await AccessibilityChannel.runLivePluginPresetScan(
                runtime: runtime.logicRuntime, settleMs: settleMs
            )
        case "track.set_instrument":
            return await AccessibilityChannel.setTrackInstrument(params: params, library: { [libraryScans, runtime] in
                if let root = libraryScans.snapshot.lastDiskScan { return root }
                let root = try runtime.scanLibraryDisk()
                libraryScans.record(root, source: "disk")
                return root
            }, runtime: runtime.logicRuntime)

        // MARK: - Project lifecycle via AX
        case "project.new":
            return await AccessibilityChannel.createEmptyProjectFromQualifiedState(runtime: runtime.logicRuntime)
        case "project.save":
            return await AccessibilityChannel.saveProject(path: params["path"], runtime: runtime.logicRuntime)
        case "project.close":
            return await AccessibilityChannel.closeProject(
                path: params["path"], saving: params["saving"].map { $0 == "yes" }, runtime: runtime.logicRuntime)
        case "project.quit":
            return await AccessibilityChannel.quitLogic(
                saving: params["saving"].map { $0 == "yes" }, runtime: runtime.logicRuntime)
        case "project.save_as":
            guard let path = params["path"] else {
                return .error("Missing 'path' parameter for project.save_as")
            }
            return await AccessibilityChannel.saveAsViaAXDialog(path: path, runtime: runtime.logicRuntime)
        case "project.bounce":
            guard let request = params[ProjectBounce.requestKey].flatMap({
                try? JSONDecoder().decode(ProjectBounce.Request.self, from: Data($0.utf8))
            }) else { return .error("Missing request for project.bounce") }
            // Logic is waited for on a dedicated queue, never on the cooperative pool.
            let logic = ExportRun.Logic.live(runtime.logicRuntime)
            return await BlockingWork.run { ProjectBounce.envelope(ProjectBounce.perform(request, logic: logic), request) }

        // MARK: - Track creation via menu click
        case "track.create_instrument":
            return await AccessibilityChannel.createTrackViaMenu(
                item: AXLocalePolicy.newSoftwareInstrumentTrackMenuItem,
                expectedTrackType: .softwareInstrument,
                confirmDialog: runtime.confirmNewTrackDialog,
                runtime: runtime.logicRuntime
            )
        case "track.create_audio":
            return await AccessibilityChannel.createTrackViaMenu(
                item: AXLocalePolicy.newAudioTrackMenuItem,
                expectedTrackType: .audio,
                confirmDialog: runtime.confirmNewTrackDialog,
                runtime: runtime.logicRuntime
            )
        case "track.create_drummer":
            // Logic 12.0.1+ renamed this leaf to `New Session Player SI Track…`, with Drummer as a
            // sub-option in the dialog that follows.
            //
            // The Logic 11 fallback that used to sit under this one was removed on 2026-09-16
            // in #907. It tried `New Drummer Track` and a Korean spelling of it, which is two of
            // the ten languages Logic ships, and neither string is in ANY locale of the pinned
            // 12.3 corpus -- Apple stopped shipping them when the item was renamed. So it was a
            // guess about an application this repository cannot read, cite or test, in two
            // languages, and widening it to ten was impossible for the same reason.
            //
            // #908 decided 2026-09-18 that Logic 11 is NOT supported, so nothing is restored here.
            // `LogicProSupport.minimumSupportedLogicVersion` is `12.0.1` and the doctor's
            // `logic.version_support` check fails below it -- which it did before the decision too,
            // and `Issue908LogicVersionFloorTests` is what now watches it refuse.
            return await AccessibilityChannel.createTrackViaMenu(
                item: AXLocalePolicy.newSessionPlayerTrackMenuItem,
                expectedTrackType: .drummer,
                confirmDialog: runtime.confirmNewTrackDialog,
                runtime: runtime.logicRuntime
            )
        case "track.create_external_midi":
            return await AccessibilityChannel.createTrackViaMenu(
                item: AXLocalePolicy.newExternalMIDITrackMenuItem,
                expectedTrackType: .externalMIDI,
                runtime: runtime.logicRuntime
            )

        case "track.delete":
            guard let index = params["index"].flatMap(Int.init), let name = params["name"] else {
                return .error(HonestContract.encodeStateC(error: .invalidParams, hint: "track.delete needs 'index' and 'name'"))
            }
            return await AccessibilityChannel.defaultDeleteTrack(index: index, name: name, runtime: runtime.logicRuntime)

        case "track.duplicate":
            guard let index = params["index"].flatMap(Int.init), let name = params["name"] else {
                return .error(HonestContract.encodeStateC(error: .invalidParams, hint: "track.duplicate needs 'index' and 'name'"))
            }
            return await AccessibilityChannel.defaultDuplicateTrack(index: index, name: name, runtime: runtime.logicRuntime)

        // MARK: - Mixer reads
        case "mixer.get_state":
            return runtime.mixerState()
        case "mixer.get_channel_strip":
            return runtime.channelStrip(params)

        // MARK: - Mixer mutations
        case "mixer.set_volume":
            return runtime.setMixerValue(params, .volume)
        case "mixer.set_pan":
            return runtime.setMixerValue(params, .pan)
        case "mixer.set_master_volume":
            return Self.defaultSetMasterLevel(params: params, runtime: runtime.logicRuntime)
        case "mixer.set_output_verified":
            return await AccessibilityChannel.setOutputVerified(params: params, runtime: runtime.logicRuntime)
        case "mixer.get_output_verified":
            return await AccessibilityChannel.getOutputVerified(params: params, runtime: runtime.logicRuntime)
        case "mixer.set_input_bus_verified":
            return await AccessibilityChannel.setInputBusVerified(params: params, runtime: runtime.logicRuntime)
        case "mixer.set_send_output_verified":
            return await AccessibilityChannel.setAssignedSendOutputVerified(params: params, runtime: runtime.logicRuntime)
        case "mixer.set_send_level_verified":
            return await Self.setSendLevelVerified(params: params, runtime: runtime.logicRuntime)
        case "mixer.set_send_mode_verified":
            return await Self.setSendModeVerified(params: params, runtime: runtime.logicRuntime)
        case "mixer.ensure_aux_bus_verified":
            return await Self.ensureAuxBus(params: params, runtime: runtime.logicRuntime)
        case "mixer.remove_aux_bus_verified":
            return await Self.removeAuxBus(params: params, runtime: runtime.logicRuntime)
        case "mixer.get_side_chain_verified", "mixer.set_side_chain_verified":
            return await Self.sideChain(params: params, writing: operation == "mixer.set_side_chain_verified", runtime: runtime.logicRuntime)
        case "mixer.get_send_bypass_verified", "mixer.set_send_bypass_verified":
            return await AccessibilityChannel.sendBypassVerified(params: params,
                writing: operation == "mixer.set_send_bypass_verified", runtime: runtime.logicRuntime)
        case "mixer.get_input_bus_verified":
            guard params.isEmpty else {
                return .error(HonestContract.encodeStateC(error: .invalidParams,
                    hint: "The physical input-bus reader accepts no indices or write inputs.",
                    extras: ["operation": operation, "write_attempted": false]))
            }
            return await AccessibilityChannel.getInputBusVerified(runtime: runtime.logicRuntime)
        case "mixer.get_send_destination_verified":
            guard params.count == 1, let raw = params["ordinal"], let ordinal = Int(raw), ordinal >= 0 else {
                return .error(HonestContract.encodeStateC(error:.invalidParams,
                    hint:"A nonnegative assigned-send ordinal is required; no write inputs are accepted.",
                    extras:["operation":operation,"write_attempted":false]))
            }
            return await AccessibilityChannel.getAssignedSendVerified(ordinal:ordinal, runtime:runtime.logicRuntime)
        // #592: `mixer.set_send` routes `[.mcu]` and MCUChannel implements it, so this arm was
        // unreachable — a reader who grepped the operation found a refusal that is not what it does.

        // MARK: - MIDI file import (AX menu navigation)
        case "midi.import_file":
            guard let path = params["path"] else {
                return .error("midi.import_file requires 'path'")
            }
            // Restrict to the SMFWriter-managed temp dir after resolving
            // symlinks and path traversal. Raw MCP callers cannot point the
            // AX open-panel keystroke at arbitrary files on the user's
            // filesystem; the legitimate producer is TrackDispatcher.record_sequence.
            guard let safePath = AccessibilityChannel.validatedMIDIImportPath(path) else {
                return .error("midi.import_file path must be a server-managed LogicProMCP temp .mid")
            }
            let logic = runtime.logicRuntime
            let watch = runtime.observesWriteEffects ? AXLogicProElements.mainWindow(runtime: logic)
                .flatMap { PanelWatch(owner: $0, runtime: logic, kind: .midi(safePath)) } : nil
            if runtime.observesWriteEffects && watch == nil {
                return .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                    hint: "MIDI import needs a readable project window without a dialog.",
                    extras: ["operation": operation, "write_attempted": false]))
            }
            let result = await runtime.importMIDIFile(safePath)
            guard let watch, watch.additions()?.isEmpty != true else { return result }
            _ = watch.identified()
            return watch.reporting(result, key: "import_panel_closed", closed: watch.close())

        // MARK: - Navigation
        case "nav.get_markers":
            // One path: `AXLogicProElements.enumerateMarkers` scrapes the dedicated Marker List
            // window's `AXTable`. The three that used to sit under it are gone -- an AppleScript
            // `tell front document → markers` that Logic 12's dictionary never exposed (removed
            // v3.1.8), an `AXRuler` scan of the arrange window, and an `AXGroup` keyword match.
            // Apple took markers out of the arrange subtree in 12.2, so the last two answered
            // empty on every build this repository pins, and an empty answer here is read as
            // "no markers" rather than "not found". Removed 2026-09-16 in #907; whether Logic 11 is
            // supported at all is #908.
            return runtime.markers()
        case "nav.open_marker_list":
            return await runtime.openMarkerList()
        case "nav.release_marker_list":
            return await Self.releaseMarkerList(runtime: runtime.logicRuntime)
        case "nav.capture_markers":
            // The caller is usually another application in front, and the capture refuses unless Logic has the
            // keyboard. Logic is brought forward as for the other marker commands; if it does not come, the
            // capture refuses by itself before anything is opened.
            _ = FrontmostGate.prepare(isFrontmost: { ProcessUtils.logicIsTheFocusedApplication() },
                                      activate: runtime.activateLogicPro, sleepMicros: { usleep($0) })
            return await Self.defaultCaptureMarkers(
                runtime: runtime.logicRuntime,
                openMarkerList: { await Self.defaultOpenMarkerListForCapture(runtime: runtime.logicRuntime) }
            )
        case "nav.create_marker":
            return await runtime.createMarker(params)
        case "nav.rename_marker":
            guard let rawIndex = params["index"], let index = Int(rawIndex), index >= 0 else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "nav.rename_marker requires 'index' as an integer >= 0"
                ))
            }
            guard let name = params["name"], !name.isEmpty else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "nav.rename_marker requires a non-empty 'name'"
                ))
            }
            return await runtime.renameMarker(["index": String(index), "name": name])
        case "nav.delete_marker":
            guard let rawIndex = params["index"], let index = Int(rawIndex), index >= 0 else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "nav.delete_marker requires 'index' as an integer >= 0"
                ))
            }
            return await runtime.deleteMarker(["index": String(index)])

        // MARK: - Project
        case "project.tempo_mode":
            return Self.projectTempoMode(params: params, runtime: runtime.logicRuntime, activate: runtime.activateLogicPro)
        case "project.set_tempo_event":
            guard let json = params["edit"],
                  let edit = try? JSONDecoder().decode(TempoMapAX.Edit.self, from: Data(json.utf8)),
                  edit.index != nil else {
                return .error(HonestContract.encodeStateC(error: .invalidParams, hint: "Invalid Tempo List edit.",
                    extras: ["verified": false, "write_attempted": false]))
            }
            return Self.accessTempoMap(runtime: runtime.logicRuntime, retained: &tempoGeneration, edit: edit,
                permittingRead: { runtime.isTrusted() && runtime.isLogicProRunning() })
        case "project.get_tempo_map":
            return Self.accessTempoMap(runtime: runtime.logicRuntime, retained: &tempoGeneration, edit: nil,
                permittingRead: { !Task.isCancelled && runtime.isTrusted() && runtime.isLogicProRunning() })
        case "project.get_info":
            // v3.1.8 (Issue #7) — AppleScript-primary fallback removed
            // (Logic 12.x dropped the `tempo` / `time signature` /
            // `count of tracks` terms). The AX path returns the window
            // title only; `ResourceHandlers.readProjectInfo` performs
            // per-field merge with `MetaData.plist` for tempo / tsig /
            // trackCount.
            return runtime.projectInfo()

        // MARK: - Regions
        case "region.get_regions":
            return AccessibilityChannel.defaultGetRegions(runtime: runtime.logicRuntime)
        case "region.move_to_playhead":
            return await AccessibilityChannel.defaultMoveSelectedRegionToPlayhead(runtime: runtime.logicRuntime)
        case "region.select_last":
            return await AccessibilityChannel.defaultSelectLastRegion(runtime: runtime.logicRuntime)
        case "region.create":
            return await AccessibilityChannel.defaultCreateRegion(params: params, runtime: runtime.logicRuntime)
        case "region.rename":
            return await AccessibilityChannel.defaultRenameRegion(params: params, runtime: runtime.logicRuntime)
        case "chord.write":
            return await AccessibilityChannel.defaultWriteChord(params: params, runtime: runtime.logicRuntime,
                mouse: runtime.observationMouseRuntime, canPostEvents: runtime.canPostEvents)
        case "chord.read":
            return await AccessibilityChannel.defaultReadChords(runtime: runtime.logicRuntime)
        // #575: the five unimplemented region operations were removed from the routing table along
        // with this arm. They now fall through to the unsupported-operation default, which is what
        // an operation nothing implements should say — "not yet implemented via AX" reads as a
        // promise, and the router no longer offers a path to it either way.

        // MARK: - Plugins
        case "plugin.insert":
            return await AccessibilityChannel.defaultInsertPlugin(params: params, runtime: runtime.logicRuntime)
        case "plugin.remove":
            return await AccessibilityChannel.defaultRemovePlugin(params: params, runtime: runtime.logicRuntime)
        // plugin.bypass / plugin.remove are still intentionally absent from
        // the public contract; no verified AX readback path exists for them.

        // MARK: - Verified plugin surface (logic_plugins.*)
        // Drift-safe inventory and verified live plugin writes. These route
        // through AX/CGEvent only, with readback as the only State-A authority
        // and State-C fail-closed behavior for unsupported or drifting UI.
        case "plugin.get_inventory":
            return await AccessibilityChannel.defaultGetPluginInventory(params: params, runtime: runtime.logicRuntime)
        case "plugin.get_host_parameter_manifest":
            return await AccessibilityChannel.defaultGetHostParameterManifest(params: params, runtime: runtime.logicRuntime)
        case "plugin.get_param_verified":
            return await AccessibilityChannel.defaultGetParamVerified(params: params, runtime: runtime.logicRuntime)
        case "plugin.get_channel_eq_state_verified":
            return await AccessibilityChannel.defaultGetChannelEQStateVerified(params: params, runtime: runtime.logicRuntime)
        case "plugin.set_param_verified":
            let before = pluginSelection()
            let result = await AccessibilityChannel.defaultSetParamVerified(
                params: params, runtime: runtime.logicRuntime, frontDocumentPath: runtime.frontDocumentPath ?? { nil })
            return before?.reportingChange(to: pluginSelection(), in: result) ?? result
        case "plugin.set_eq_band_verified":
            let before = pluginSelection()
            let result = await AccessibilityChannel.defaultSetEQBandVerified(
                params: params, runtime: runtime.logicRuntime, frontDocumentPath: runtime.frontDocumentPath ?? { nil })
            return before?.reportingChange(to: pluginSelection(), in: result) ?? result
        case "plugin.insert_verified":
            return await AccessibilityChannel.defaultInsertVerified(
                params: params, runtime: runtime.logicRuntime,
                frontDocumentPath: runtime.frontDocumentPath ?? { nil })
        case "plugin.set_bypass_verified":
            return await AccessibilityChannel.insertBypassVerified(params: params, runtime: runtime.logicRuntime)

        // MARK: - Automation
        // #592: `automation.set_mode` routes `[.mcu, .midiKeyCommands, .cgEvent]` — accessibility is
        // not in its chain and the key-command channel carries it, so this arm was unreachable too.

        default:
            return .notSent("Unsupported AX operation: \(operation)")
        }
    }

    nonisolated func healthCheck() async -> ChannelHealth {
        await connectionHealth(probe: false)
    }

    static let roleUnanswered = "Could not verify Logic Pro's Accessibility application role."

    // Creating an AX reference is local. Require an actual reply for diagnostics,
    // without adding a round trip to every route or using a failed probe to select MCU.
    nonisolated func connectionHealth(probe: Bool) async -> ChannelHealth {
        guard runtime.isTrusted() else {
            return .unavailable("Accessibility not trusted — add this process in System Preferences")
        }
        guard runtime.isLogicProRunning() else {
            return .unavailable("Logic Pro is not running")
        }
        guard let app = runtime.appRoot() else {
            return .unavailable("Cannot access Logic Pro AX element")
        }
        if probe && runtime.observesWriteEffects {
            func readRole() -> Result<String?, AXHelpers.AXStatusError> {
                AXHelpers.getAttributeResult(app, kAXRoleAttribute as String, runtime: runtime.logicRuntime.ax)
            }
            let timing = AXHelpers.readTiming
            let start = timing.now()
            var role = readRole()
            // Confirm a transient redraw once. Never double a full messaging wait.
            if case .failure(let error) = role, error.raw == AXError.cannotComplete.rawValue,
               start.duration(to: timing.now()) < AXHelpers.ReadFailures.slow {
                timing.pauseBeforeReread()
                role = readRole()
            }
            guard case .success(let value) = role, value == kAXApplicationRole as String else {
                return .unavailable(Self.roleUnanswered)
            }
        }
        return .healthy(detail: "AX connected to Logic Pro")
    }

    /// Test-only seam for T6 cache-split coverage. Production call sites go
    /// through `runDiskScan`. Internal so
    /// the `@testable import` surface sees it, external does not.
    func seedLastScanForTest(_ root: LibraryRoot, source: String) {
        libraryScans.record(root, source: source)
    }

    /// `library.scan_all`: the user's and the app bundle's patch folders on disk, without Logic. A walk
    /// through the Library itself loaded patches: Logic loads a patch on the selected track when its row is
    /// selected, so listing by clicking changed the project.
    private func runDiskScan() -> ChannelResult {
        do {
            let root = try runtime.scanLibraryDisk()
            libraryScans.record(root, source: "disk")
            _ = Self.writeInventoryJSON(root)
            return Self.encodeLibraryRoot(root, sourceTag: "disk")
        } catch {
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable, hint: "library.scan_all could not read Logic's patch folders: \(error)",
                extras: ["operation": "library.scan_all", "write_attempted": false]))
        }
    }

    // MARK: - Removed in v3.1.8 (Issue #7)
    //
    // The v3.1.5 AppleScript-primary read helpers (`markersViaAppleScript`,
    // `projectInfoViaAppleScript`, `tracksViaAppleScript`) have been removed.
    //
    // Background: v3.1.5 introduced these helpers because AX scrapes were
    // panel-focus dependent on Logic 12.x. The intent was to query
    // `tell front document → tracks / markers / tempo` directly. Logic Pro
    // 12.0+ ships an AppleScript scripting dictionary that does NOT expose
    // any of those terms — every call returns -2753 ("variable is not
    // defined"). The helpers therefore added a wasted IPC round-trip on
    // every poll without ever supplying real data on the targeted platform.
    //
    // The Issue #3/#4/#5 fix has moved to the resource layer
    // (`ResourceHandlers.readProjectInfo` / `readTracks`) which now reads
    // `MetaData.plist` directly via `LogicProjectFileReader` for the
    // project-file tier. The AX path stays as the live tier (hardened in
    // T6: strict `getTrackHeaders` / `allTrackHeaders`; AXRuler-based
    // `enumerateMarkers`).


    // MARK: - JSON encoding

    static func encodeResult<T: Encodable>(_ value: T) -> ChannelResult {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(value)
            guard let json = String(data: data, encoding: .utf8) else {
                return .error("Failed to encode result to UTF-8")
            }
            return .success(json)
        } catch {
            return .error("JSON encoding failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Errors

enum AccessibilityError: Error, CustomStringConvertible {
    case notTrusted

    var description: String {
        switch self {
        case .notTrusted:
            return "Process is not trusted for Accessibility. Add it in System Preferences > Privacy & Security > Accessibility."
        }
    }
}
