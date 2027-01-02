@preconcurrency import ApplicationServices
import AppKit
import Foundation
import os

/// #1906 Phase 2: plug-in parameters, Channel EQ bands and insert bypass through Logic's
/// TouchOSC control-surface plug-in, so they need no click, no plug-in window and no focus.
///
/// The surface acts on the SELECTED track. Every operation proves, before it sends a value, that
/// the selected track, the insert and the parameter are the requested ones, from what Logic
/// itself reports. Anything it cannot prove is refused with `surface_not_applicable`; any
/// selection, plug-in focus or parameter page it moved is walked back, and the router goes on to
/// the Accessibility channel. A write is reported only from the value Logic echoes back after it,
/// never from the send.
///
/// Reading rules (#1911 review):
/// - Logic answers with a bundle of the addresses whose value differs from what it last sent, in
///   address order; an answer over about 3040 bytes goes on in a second datagram, and either can
///   be lost. After any action the channel waits for the action's own echo, then for a quiet window
///   in which nothing more arrives, so every message that did arrive is in before anything is read.
/// - An identity reading (track name, plug-in name, parameter name) counts only when it arrived
///   after the action that should have changed it, and agrees with its sibling (the track name
///   must be the header at the reported track number).
/// - A value write counts only when Logic echoes the control value that was sent; a different
///   control value (automation, another surface, a late echo) is a conflict, never a success.
///
/// Surface pages (fixed address map of Logic's TouchOSC plug-in, see #1906):
/// - `/3`: the selected strip. `trackname`, `track#`, `track+`/`track-`, `insertnameN` and
///   `insertbypass/(13-N)/1` for insert N in 1…12 (a bypassed name echoes with a `*` prefix),
///   `mInsertEdit/(13-N)/1` makes insert N the focused plug-in,
///   and the focused plug-in: `pluginname`, `page#`, `page+`/`page-`, 16 `parnameN` / `parN`
///   (0…1) / `valueN` (display) slots.
/// - `/4`: the selected strip's Channel EQ: per band `<b>frq`, `<b>q` and gain, each with a
///   `…val` display address.
actor OSCChannel: Channel {
    nonisolated let id: ChannelID = .osc

    struct ParameterSpec: Sendable {
        let displayName: String
        let unit: String
        let tolerance: Double
    }

    struct Host: Sendable {
        /// The surface is opt-in: it advertises a Bonjour service and opens a UDP port.
        var enabled: @Sendable () -> Bool
        /// Arrange track names by header index (AX read, no focus or click).
        var trackNames: @Sendable () async -> [Int: String]?
        /// Name and occupied insert names (by physical slot index) of the strip bound by the
        /// dispatcher in `AXMixerStripBinding.current` (AX read).
        var boundStrip: @Sendable () async -> (name: String, inserts: [Int: String])?
        var boundSends: @Sendable () async -> (name: String, slots: [SendSlotObservation], track: Int?)? = { nil }
        /// Bypass of each occupied insert of that strip as its Mixer shows it (AX read); nil: unreadable.
        var boundBypass: @Sendable () async -> [Int: Bool]? = { nil }
        var frontDocumentPath: @Sendable () async -> String?
        /// The document the Arrange window shows, as the Accessibility inventory names it (AX read).
        var project: @Sendable () async -> AXPluginTrackBinding.ProjectObservation? = { nil }
        var enable: @Sendable () -> Void
        /// Wait after a page switch for Logic's page push.
        var pageSettleMs: Int
        /// How long an action's own echo may take.
        var echoTimeoutMs: Int
        /// After an action's echo, no further message for this long means Logic has finished.
        var quietMs: Int = 40
        /// The longest Logic takes to send everything one action causes. A navigation step is not
        /// read before this has passed, so a late message from it cannot be taken for the next one's.
        var latencyBoundMs: Int = 120
        var disable: @Sendable () -> Void = {}
        /// Closes Logic's Control Surface Setup window if it is open (it opens when a new surface
        /// connects). nil: none was open; false: it did not close.
        var closeSetupWindow: @Sendable () -> Bool? = { nil }
        /// Whether Logic's Control Surface Setup window is open; one the user opened is left alone.
        var setupWindowOpen: @Sendable () -> Bool = { false }
        /// Presses Connect on Logic's "OSC app … wants to connect" alert when it names this
        /// surface. nil: no such alert; false: it was there and did not go away.
        var pressConnectAlert: @Sendable () -> Bool? = { nil }
        /// The app that owns the keyboard (the frontmost one), read live; nil when it did not read.
        var frontmostApp: @Sendable () -> FrontmostApp? = { nil }
        /// Asks the app with this pid to come to the front: no click, no key. False when it
        /// could not be asked.
        var activateApp: @Sendable (pid_t) -> Bool = { _ in false }
        /// Catalog facts for a plug-in parameter OSC can read back: display unit and tolerance.
        var parameterSpec: @Sendable (_ pluginID: String, _ paramKey: String) -> ParameterSpec? = OSCChannel.catalogParameterSpec
        /// How many Logic Pro processes run, and the version of the one when there is exactly one.
        var logicInstances: @Sendable () -> (count: Int, version: String?) = { (1, LogicProSupport.latestValidatedLogicVersion) }
        /// A cached echo older than this is not evidence for a read unless Logic sent it during the
        /// read or de-duplicated it on a page it just pushed.
        var echoMaxAgeMs: Int = 5_000
        /// Indices of the Arrange track headers Logic marks selected (AX read; the closure answers
        /// nil when unreadable). Without it the Arrange selection is not checked.
        var selectedTracks: (@Sendable () async -> [Int]?)? = nil
        /// Starts watching Logic's plug-in editor windows; nil hook: windows are not checked.
        var watchEditorWindows: (@Sendable () async -> (any OSCEditorWindowWatch)?)? = nil
        /// How long Logic may take to open the editor after an insert focus press.
        var editorOpenMs: Int = 0
        /// How long a newly connected surface may take to answer its first page message (LB-53).
        var surfaceReadyMs: Int = 0

        static let enableMarker: URL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LogicProMCP/osc-surface-enabled")

        /// The marker is the user's machine-wide switch. A test process never reads it: a test that
        /// builds a production server would otherwise advertise a real surface, and Logic answers a
        /// surface it discovers with a connect alert that blocks whoever uses Logic next (LB-42).
        static func productionEnabled(isTestProcess: Bool, environment: [String: String], markerExists: () -> Bool) -> Bool {
            guard !isTestProcess else { return false }
            return environment["LOGIC_MCP_OSC_SURFACE"] == "1" || markerExists()
        }

        static let production = Host(
            enabled: {
                productionEnabled(isTestProcess: MachineLockDirectory.testFrameworkIsLoaded(),
                                  environment: ProcessInfo.processInfo.environment,
                                  markerExists: { FileManager.default.fileExists(atPath: enableMarker.path) })
            },
            trackNames: { AXLogicProElements.trackNames() },
            boundStrip: {
                guard ControlSelection.covered == .insertState, let binding = AXMixerStripBinding.current,
                      let name = AXPluginInstanceIdentity.stripName(binding.strip, runtime: .production),
                      let slots = AXLogicProElements.pluginSlots(in: binding.strip) else { return nil }
                return (name, Dictionary(slots.map { ($0.index, $0.name) }) { first, _ in first })
            },
            boundSends: {
                guard ControlSelection.covered == .sendLevel,
                      (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      let binding = AXMixerStripBinding.current, binding.currentIndex(runtime: .production) != nil,
                      let name = AXPluginInstanceIdentity.stripName(binding.strip, runtime: .production),
                      let slots = AXLogicProElements.sendSlotObservations(in: binding.strip, runtime: AXLogicProElements.Runtime.production.ax)
                else { return nil }
                guard let pair = AXMixerStripBinding.outputAssociation, pair.strip.matches(binding),
                      let track = pair.track.currentIndex() else { return nil }
                return (name, slots, track)
            },
            boundBypass: {
                guard let binding = AXMixerStripBinding.current else { return nil }
                var states: [Int: Bool] = [:]
                guard AXLogicProElements.pluginSlots(in: binding.strip, observingSlots: { slots in
                    for slot in slots { states[slot.index] = slot.isBypassed }
                }) != nil else { return nil }
                return states
            },
            frontDocumentPath: { await AppleScriptChannel.currentDocumentPath() },
            project: {
                let runtime = AXLogicProElements.Runtime.production
                return AXLogicProElements.mainWindow(runtime: runtime)
                    .flatMap { AXPluginTrackBinding.projectObservation(ofArrangeWindow: $0, runtime: runtime) }
            },
            enable: {
                try? FileManager.default.createDirectory(
                    at: enableMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: enableMarker.path, contents: Data())
            },
            // From 1500 recorded presses on Logic 13.0: a page answers within 37 ms, a value within 36, a track
            // step in two datagrams within 88, an insert press within 619 (waited for by its own echo).
            pageSettleMs: 120,
            echoTimeoutMs: 800,
            quietMs: 60,
            latencyBoundMs: 120,
            disable: { try? FileManager.default.removeItem(at: enableMarker) },
            closeSetupWindow: {
                var runtime = ControlSurfaceSetup.Runtime.production()
                runtime.sleep = { Thread.sleep(forTimeInterval: $0) }
                return ControlSurfaceSetup.closeSetupWindowIfOpen(runtime: runtime)
            },
            setupWindowOpen: { ControlSurfaceSetup.setupWindowIsOpen(runtime: .production()) },
            pressConnectAlert: {
                var runtime = ControlSurfaceSetup.Runtime.production()
                runtime.sleep = { Thread.sleep(forTimeInterval: $0) }
                return ControlSurfaceSetup.pressOSCConnectAlertIfShown(runtime: runtime)
            },
            frontmostApp: {
                // The accessibility server's focused application, the app keystrokes go to. It
                // answers only after this process has spoken to the window server.
                _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                guard let pid = ProcessUtils.focusedApplicationPID() else { return nil }
                let app = NSRunningApplication(processIdentifier: pid)
                return FrontmostApp(pid: pid, bundleID: app?.bundleIdentifier, name: app?.localizedName)
            },
            activateApp: { pid in
                guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
                return ProcessUtils.runAppKit { app.activate() } ?? app.activate()
            },
            logicInstances: OSCChannel.runningLogicInstances,
            echoMaxAgeMs: 5_000,
            selectedTracks: { AXLogicProElements.selectedTrackIndices() },
            watchEditorWindows: { AXEditorWindowWatch() },
            editorOpenMs: 1_500,
            surfaceReadyMs: 8_000
        )
    }

    /// Units Logic renders as a number the surface shows; normalized, index and raw AX units
    /// have no OSC display to compare with.
    /// The step Logic shows a unit in. A catalog entry without a tolerance of its own is read back to
    /// half of it: the display cannot tell two closer values apart.
    static let displayStep: [String: Double] = ["dB": 0.1]
    static let displayUnits: Set<String> = ["dB", "Hz", "ms", "%", "Q", "ratio", ":1"]

    @Sendable static func catalogParameterSpec(pluginID: String, paramKey: String) -> ParameterSpec? {
        guard let metadata = VerifiedPluginCatalog.productionEntryLookup(pluginID)?
                .parameters.first(where: { $0.id == paramKey }),
              let unit = metadata.unit, displayUnits.contains(unit),
              let tolerance = metadata.tolerance ?? displayStep[unit].map({ $0 / 2 }) else {
            return nil
        }
        return ParameterSpec(displayName: metadata.displayName, unit: unit, tolerance: tolerance)
    }

    static let insertSlotCount = 12
    static let parameterSlotCount = 16
    static let parameterPageLimit = 256
    private var parameterDeadlineMs = Int.max
    /// A sent 0…1 control value and Logic's echo of it agree to this much.
    static let controlEchoTolerance = 0.005

    let link: any OSCSurfaceLink
    let host: Host
    private var started = false
    private var suspended = false
    private(set) var feedbackPending = false
    private var startFailure: String?
    /// Bringing the link up spawns ps, ipconfig and dns-sd; it runs beside the server's startup
    /// so `initialize` is never held behind it. Everything that needs the link awaits it.
    private var connectionDeadline = 0
    private var linkStart: Task<Void, Never>?
    private var page: Int?
    /// Inverse presses of every selection / focus / parameter-page move this operation made,
    /// in order, so a refusal can walk Logic back to where it was.
    var undo: [(page: Int, address: String, echo: String)] = []
    /// The surface's track number before this operation's first track move, read fresh. `walkBack`
    /// returns to it by position, so a step whose echo came late (and so was never recorded, or
    /// whose inverse was dropped) cannot leave another track selected.
    private var originTrackNumber: Int?
    /// Sequence mark of the last track step Logic did not answer in time: it may still land.
    private var unansweredTrackStep: UInt64?
    /// Sequence number when the current operation started.
    var operationStart: UInt64 = 0
    /// Mark of the last track step (operation start if none). What arrived before it, also in this
    /// operation, may be the neighbour's.
    var trackMark: UInt64 = 0
    private var closestReading: String?
    /// `pageMark` of a page that came back after a blank one (nil: none in this operation).
    private var blankedMark: UInt64?
    /// The insert this operation focused on the surface.
    private var focusedInsert: Int?
    /// Sequence mark of the last plug-in focus move in this operation (operation start if none).
    private var focusMark: UInt64 = 0
    /// What the last parameter-slot search saw, page by page, and why it stopped: the refusal
    /// reports it so a slot that could not be proved says which names Logic sent for which page.
    private var slotSearch: [[String: Any]] = []
    private var slotSearchStop: String?
    var lastWriteAt: Int?
    /// Lists `apply_parameters_verified` wrote, by idempotency key.
    var applied: [String: AppliedParameters] = [:]
    /// Parameter index maps read from Logic's pages, by normalized surface plug-in name.
    private var maps: [String: PluginParamIndexMap] = [:]
    /// Sequence mark of the last parameter page move (or focus move) in this operation.
    private var pageMark: UInt64 = 0
    /// The Arrange headers as one AX read shows them: which are selected, and every name.
    private struct ArrangeRead: Equatable {
        let selected: [Int]
        let names: [Int: String]
    }
    /// This operation pressed a surface track step.
    private var surfaceTrackMoved = false
    /// Read through AX right before that first step (nil: unreadable), with the surface's track then.
    private var arrangeBefore: ArrangeRead?
    private var surfaceTrackBefore: Int?
    /// The last selection the restore check read (nil: unread or unreadable), and why it failed.
    private var arrangeSelectionObserved: [Int]?
    private var arrangeUnprovedReason: String?
    /// Why `selectTrack` gave up, when it is something other than the track itself.
    var selectionRefusal: String?
    /// Logic was the frontmost app when the current page was last sent.
    private var logicWasFrontAtPage = false
    /// Editor windows open when the operation started (nil: not watched or unreadable).
    private var editorWatch: (any OSCEditorWindowWatch)?
    private var editorWatchFailed = false
    /// An insert focus press moved focus in this operation: Logic may be opening an editor.
    private var focusPressed = false
    /// When the last insert press went out: its editor window comes within `editorOpenMs` of that.
    private var focusPressedAt = 0

    init(link: any OSCSurfaceLink = UDPOSCSurface(), host: Host = .production) {
        self.link = link
        self.host = host
    }

    // MARK: - Channel

    func start() async throws {
        guard host.enabled() else { return }
        _ = beginLinkStart()
    }

    func stop() async {
        await linkStart?.value
        guard started else { return }
        await link.stop()
        started = false
        feedbackPending = false
    }

    /// Only a routed request waits for discovery. A retained binding can be
    /// silent until the first page request, so socket ownership also counts.
    /// Share one window from publication across all callers and retries.
    func connectionHealthForRequest() async -> ChannelHealth {
        var health = await healthCheck()
        while started, !suspended, !health.available, !Task.isCancelled {
            let remaining = connectionDeadline - (await link.milliseconds())
            guard remaining > 0 else { break }
            let delay = min(200, remaining)
            if let deadline = OperationTraceContext.current?.deadline,
               ContinuousClock.now.advanced(by: .milliseconds(delay)) >= deadline { break }
            await link.pause(milliseconds: delay)
            health = await healthCheck()
        }
        return health
    }

    func healthCheck() async -> ChannelHealth {
        await linkStart?.value
        guard started, !suspended else {
            return .unavailable(startFailure ?? "OSC surface not set up (logic_system setup_control_surface surface=osc)")
        }
        guard await link.isConnected() else {
            return .unavailable("OSC surface advertised but Logic has not connected to it")
        }
        return .healthy(detail: feedbackPending ? "OSC enabled, awaiting fresh feedback" : "OSC surface connected")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        guard !suspended else { return refuse(operation, "OSC is disabled") }
        // Share the remaining request time across every pass, including the list worker.
        let now = await link.milliseconds()
        let remaining = ContinuousClock.now.duration(to: OperationTraceContext.current?.deadline
            ?? ContinuousClock.now.advanced(by: .seconds(DeadlineClass.long.seconds))).components
        parameterDeadlineMs = now + Int(remaining.seconds) * 1000 + Int(remaining.attoseconds / 1_000_000_000_000_000)
        undo = []
        listStopped = false
        originTrackNumber = nil
        unansweredTrackStep = nil
        operationStart = await link.sequence()
        trackMark = operationStart
        focusedInsert = nil
        blankedMark = nil
        focusMark = operationStart
        pageMark = operationStart
        surfaceTrackMoved = false
        arrangeBefore = nil
        surfaceTrackBefore = nil
        arrangeSelectionObserved = nil
        arrangeUnprovedReason = nil
        selectionRefusal = nil
        focusPressed = false
        editorWatch = nil
        editorWatchFailed = false
        if let watch = host.watchEditorWindows {
            editorWatch = await watch()
            editorWatchFailed = editorWatch == nil
        }
        let result: ChannelResult
        var readOnly = false
        switch operation {
        case "plugin.set_eq_band_verified": result = await setEQBand(params)
        case "plugin.set_param_verified": result = await setParameter(params)
        case "plugin.set_bypass_verified": result = await setBypass(params)
        case "plugin.get_param_verified": readOnly = true; result = await getParameter(params)
        case "plugin.get_channel_eq_state_verified": readOnly = true; result = await getChannelEQState(params)
        case "plugin.plan_parameter_changes": readOnly = true; result = await planParameterChanges(params)
        case "plugin.get_parameters_verified": readOnly = true; result = await getParameters(params)
        // A cancelled task no longer waits, and a wait cut short reads too early: the list runs in its own
        // task, stops at its next row, and puts back what it wrote.
        case "plugin.apply_parameters_verified", "plugin.undo_parameters_verified":
            let work = Task { operation.hasSuffix("undo_parameters_verified") ? await undoParameters(params) : await applyParameters(params) }
            result = await withTaskCancellationHandler { await work.value } onCancel: { Task { await self.stopList() } }
        case "mixer.set_send_level_verified": result = await sendLevel(params)
        case "plugin.get_inventory": readOnly = true; result = await getInventory(params)
        default: return refuse(operation, "OSC does not carry \(operation)")
        }
        let editorClosed = await closeOpenedEditors()
        if result.isSuccess, !readOnly {
            var facts: [String: Any] = ["editor_window_restored": editorClosed]
            // A write leaves its target's track selected, like the same write through accessibility, which says so.
            if surfaceTrackMoved, let before = arrangeBefore, let after = await readArrange(),
               before.names == after.names, before.selected != after.selected {
                facts["observed_track_selection"] = ["before": before.selected, "after": after.selected]
            }
            return .success(Self.merging(facts, into: result.message))
        }
        if readOnly, result.isSuccess, !undo.isEmpty || originTrackNumber != nil || !editorClosed {
            // A read hands Logic back as it found it even when it succeeds.
            guard await walkBack(), editorClosed else {
                return .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                    hint: "the read succeeded but the surface's selection, plug-in focus or page could not be proved restored",
                    extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "navigation_restored": false,
                             "editor_window_restored": editorClosed, "fallback_unsafe": true, "write_attempted": false]))
            }
            guard await arrangeSelectionRestored() else {
                // The value was read; only the Arrange selection's return is unproved.
                return .success(Self.merging(arrangeUnverified().merging([
                    "success": true, "verified": false, "state": "B",
                    "reason": HonestContract.UncertainReason.readbackUnavailable.rawValue,
                    "editor_window_restored": true, "fallback_unsafe": true, "write_attempted": false,
                ]) { _, new in new }, into: result.message))
            }
            return .success(Self.merging(["navigation_restored": true, "editor_window_restored": true], into: result.message))
        }
        if readOnly, result.isSuccess {
            // Nothing was moved, so nothing needs restoring.
            return .success(Self.merging(["navigation_restored": true], into: result.message))
        }
        guard !result.isSuccess, !undo.isEmpty || originTrackNumber != nil || !editorClosed
        else { return result }
        // Anything but success hands Logic back as it was found: selection, plug-in focus and
        // parameter page. The report says whether that was proved.
        var restored = await walkBack() && editorClosed
        if restored { restored = await arrangeSelectionRestored() }
        guard restored else {
            let inner = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any]
            if operation.hasSuffix("_parameters_verified"), !readOnly {
                // A list answers row by row: that stays readable, with what is wrong about the surface beside it.
                return .error(Self.merging(arrangeUnverified().merging([
                    "navigation_restored": false, "editor_window_restored": editorClosed, "fallback_unsafe": true, "safe_to_retry": false,
                ]) { _, new in new }, into: result.message))
            }
            // Logic may be left on another track, plug-in or page: nothing else may act on it.
            return .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "The surface's selection, plug-in focus or page could not be proved restored after: \(result.message)",
                extras: arrangeUnverified().merging(["operation": operation, "channel": ChannelID.osc.rawValue,
                         "navigation_restored": false, "editor_window_restored": editorClosed,
                         "fallback_unsafe": true,
                         "write_attempted": inner?["write_attempted"] as? Bool ?? !readOnly]) { _, new in new }))
        }
        return result.with(message: Self.merging(["navigation_restored": true, "editor_window_restored": true], into: result.message))
    }

    /// The caller is gone: the running list stops before its next row.
    var listStopped = false
    func stopList() { listStopped = true }

    // MARK: - Setup

    struct FrontmostApp: Equatable, Sendable {
        let pid: pid_t
        let bundleID: String?
        let name: String?

        var label: String { name ?? bundleID ?? "pid \(pid)" }
    }

    /// The app in front before the setup advertised the surface, the app in front after it, and
    /// whether the setup brought the first one back. Logic activates itself to show its connect
    /// alert (LB-35), so the setup that caused that hands the foreground back.
    struct FrontmostRestore: Equatable, Sendable {
        let before: FrontmostApp?
        let after: FrontmostApp?
        let restoreAttempted: Bool
        /// nil when the app in front before could not be read, so there was nothing to restore to.
        let restored: Bool?
    }

    enum SetupOutcome: Equatable, Sendable {
        /// `setupWindowClosed`: nil when Logic opened no Control Surface Setup window.
        case connected(messages: UInt64, setupWindowClosed: Bool?, connectAlertPressed: Bool = false,
                       frontmost: FrontmostRestore? = nil)
        case enabledPendingFeedback
        case waitingForConnect
        case failed(String)
    }

    /// Enables the surface (persisted), advertises it and presses a view-only control until Logic
    /// answers. The first time, Logic asks once to connect the surface and someone must confirm
    /// it; after that Logic re-binds by itself.
    func setUp(timeoutMs: Int = 20_000) async -> SetupOutcome {
        // A retained surface can suppress every unchanged bank and page message.
        // A parameter read proves the connection by eliciting fresh values.
        if started, suspended || feedbackPending, await link.sequence() > 0 {
            host.enable()
            suspended = false
            feedbackPending = true
            page = nil
            return .enabledPendingFeedback
        }
        // Read before anything is advertised: the connect alert brings Logic to the front.
        let frontBefore = host.frontmostApp()
        let before = await link.sequence()
        host.enable()
        await startLink()
        guard started else { return .failed(startFailure ?? "OSC surface did not start") }
        let setupWindowWasOpen = host.setupWindowOpen()
        let deadline = await link.milliseconds() + timeoutMs
        var alertPressed = false
        var probe = 0
        while await link.milliseconds() < deadline {
            // A press raises the initial consent alert. A retained binding at bank one
            // can suppress every identical bank- message. Alternate view pages to
            // elicit fresh feedback without stepping the bank again.
            if probe == 0 || (probe == 1 && alertPressed) {
                _ = await link.send("/1/bank-", [.float(1)])
            } else {
                await showPage(probe.isMultiple(of: 2) ? 1 : 3, force: true)
            }
            probe += 1
            for _ in 0..<15 {
                let now = await link.sequence()
                if now > before {
                    // Logic opens its Control Surface Setup window for a newly connected surface;
                    // the setup that caused it closes it.
                    await link.pause(milliseconds: host.latencyBoundMs)
                    // Only a window this setup caused is closed; one the user had open stays.
                    let closed = setupWindowWasOpen ? nil : host.closeSetupWindow()
                    suspended = false
                    feedbackPending = false
                    return .connected(messages: now - before, setupWindowClosed: closed,
                                      connectAlertPressed: alertPressed,
                                      frontmost: await restoreFrontmost(frontBefore))
                }
                // First connection: Logic asks whether this surface may connect. The setup was
                // consented to, so it answers the alert itself (AX press, no mouse, no focus).
                if !alertPressed, host.pressConnectAlert() == true { alertPressed = true }
                await link.pause(milliseconds: 100)
            }
        }
        return .waitingForConnect
    }

    /// Brings back the app that was in front before the setup when another one (Logic, raised by
    /// its connect alert) is in front now, then reads the front app again to prove it.
    /// nil when the front app read neither before nor after (nothing observed to report).
    private func restoreFrontmost(_ before: FrontmostApp?) async -> FrontmostRestore? {
        var now = host.frontmostApp()
        guard let before else {
            return now.map { FrontmostRestore(before: nil, after: $0, restoreAttempted: false, restored: nil) }
        }
        guard now?.pid != before.pid else {
            return FrontmostRestore(before: before, after: now, restoreAttempted: false, restored: true)
        }
        // Only Logic (raised by its connect alert) is taken out of the front. Any other app in front
        // now is one the user switched to during the setup, and it keeps the focus.
        guard let bundle = now?.bundleID, LogicProTarget.knownVariants.contains(where: { $0.bundleID == bundle }) else {
            return FrontmostRestore(before: before, after: now, restoreAttempted: false, restored: false)
        }
        if host.activateApp(before.pid) {
            for _ in 0..<20 {
                await link.pause(milliseconds: 50)
                now = host.frontmostApp()
                if now?.pid == before.pid { break }
            }
        }
        return FrontmostRestore(before: before, after: now, restoreAttempted: true, restored: now?.pid == before.pid)
    }

    /// Logic keeps its binding while it runs. Keep the UDP listener until server
    /// shutdown, but withdraw this channel from routing and refuse direct use.
    func disable() async {
        suspended = true
        host.disable()
    }

    private func startLink() async {
        await beginLinkStart().value
    }

    private func beginLinkStart() -> Task<Void, Never> {
        if let pending = linkStart { return pending }
        let task = Task { await self.bringUpLink() }
        linkStart = task
        return task
    }

    private func bringUpLink() async {
        defer { linkStart = nil }
        guard !started else { return }
        do {
            try await link.start()
            connectionDeadline = await link.milliseconds() + host.surfaceReadyMs
            started = true
            startFailure = nil
        } catch {
            startFailure = "OSC surface failed to start: \(error.localizedDescription)"
            Log.warn(startFailure ?? "", subsystem: "osc")
        }
    }

    // MARK: - Channel EQ band

    private func setEQBand(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.set_eq_band_verified"
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let insert = params["insert"].flatMap(Int.init), insert >= 0,
              let band = params["band"], let parameter = params["parameter"],
              let value = params["value"].flatMap(Double.init), value.isFinite,
              let entry = ChannelEQBandCatalog.parameter(bandName: band, parameterName: parameter),
              let unit = entry.displayUnit, params["unit"] == unit,
              let addresses = Self.eqAddresses(band: entry.bandName, parameter: entry.parameterName) else {
            return refuse(operation, "only Hz, dB and Q values of a named Channel EQ band are set through OSC")
        }
        if let refusal = await preflight(operation, params, write: true) { return refusal }
        let channelEQ = "logic.stock.effect.channel_eq"
        guard let selected = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, selectionRefusal ?? "the selected track could not be proved to be track \(track)")
        }
        guard await insertName(Self.channelEQTarget, at: insert) != nil else {
            return refuse(operation, "insert \(insert) is not the only Channel EQ on '\(selected.name)'")
        }
        let pageMark = await link.sequence()
        await showPage(4, force: true)
        await quiet(after: pageMark)
        guard await latestText("/4/trackname") == selected.name,
              await pluginTrackAgrees(selected.number) else {
            return refuse(operation, "the Channel EQ page does not show '\(selected.name)'")
        }
        let identity: [String: Any] = [
            "track_index": track, "track_name": selected.name, "insert_index": insert,
            "plugin_id": channelEQ, "band": entry.bandName, "parameter": entry.parameterName,
        ]
        guard let start = await arrivedEQ([addresses], since: pageMark, selected: selected).values[addresses.display] else {
            return refuse(operation, "Logic did not send the start value of \(addresses.display) during this operation; "
                + Self.equalNeighbourEQ)
        }
        // The write starts from this number and puts it back on failure.
        guard start.control != nil else {
            return refuse(operation, "Logic did not send \(addresses.control) during this operation, so the write has no start position")
        }
        return await drive(operation: operation, control: addresses.control, display: addresses.display,
                           target: value, tolerance: 0, unit: unit, identity: identity)
    }

    static let equalNeighbourEQ = "it does not repeat a value the neighbouring track's Channel EQ shares"

    /// Control and display addresses on page 4. Gain is `/4/gain/<band-1>`, and the first peak
    /// names its Q `lowq` / `loqval` where every other band uses `<b>q` / `<b>qval`.
    static func eqAddresses(band: String, parameter: String) -> (control: String, display: String)? {
        let prefixes = ["Low Cut": "hpf", "Low Shelf": "loslv", "Peak 1": "lo", "Peak 2": "lomid",
                        "Peak 3": "himid", "Peak 4": "hi", "High Shelf": "hislv", "High Cut": "lpf"]
        let ordinals = ["Low Cut": 1, "Low Shelf": 2, "Peak 1": 3, "Peak 2": 4, "Peak 3": 5,
                        "Peak 4": 6, "High Shelf": 7, "High Cut": 8]
        guard let prefix = prefixes[band], let ordinal = ordinals[band] else { return nil }
        switch parameter {
        case "Frequency":
            return ("/4/\(prefix)frq", "/4/\(prefix)frqval")
        case "Q":
            return prefix == "lo" ? ("/4/lowq", "/4/loqval") : ("/4/\(prefix)q", "/4/\(prefix)qval")
        case "Gain":
            guard (2...7).contains(ordinal) else { return nil }
            return ("/4/gain/\(ordinal - 1)", "/4/\(prefix)gainval")
        default:
            return nil
        }
    }

    // MARK: - Plug-in parameter

    /// The unit of a raw surface control value, 0…1. It is the value Logic echoes on `/3/parN`,
    /// distinct from any Accessibility unit, so it is never confused with one.
    static let controlUnit = "osc_control"
    /// Controls Logic rounds to a grid of this many steps, measured on Logic 13.0 over the whole range
    /// (LB-54). It answers with the grid value, and with nothing when the value does not change.
    static let steppedControls: [String: Double] = ["/4/loslvq": 52, "/4/hislvq": 52]

    /// The value Logic holds after `value` was written to `control`.
    static func landing(_ control: String, _ value: Double) -> Double {
        steppedControls[control].map { (value * $0).rounded() / $0 } ?? value
    }

    /// The slot N of `/3/parN`; nil for any other control.
    static func parameterSlot(_ control: String) -> Int? {
        control.hasPrefix("/3/par") ? Int(control.dropFirst(6)) : nil
    }

    static let channelEQTarget = OSCPluginTarget(requested: "Channel EQ")!

    private enum ParameterMode {
        /// A catalog parameter whose display Logic renders in `spec.unit`: driven to the display.
        case display(ParameterSpec)
        /// Any parameter on the plug-in's pages: the surface control value, confirmed by echo.
        case control
        /// A parameter whose every value was read from Logic: written in one step, proved by its text.
        case measured(SurfaceParameter)
    }

    private struct ParameterTarget {
        let track: Int
        let insert: Int
        let plugin: OSCPluginTarget
        let param: String
        let paramKey: String?
        let mode: ParameterMode
        let names: [String]

        var rawUnit: String {
            switch mode {
            case .display(let spec): return spec.unit
            case .measured(let entry): return entry.unit
            case .control: return OSCChannel.controlUnit
            }
        }
    }

    /// Resolves the plug-in, the parameter and how it is read back. Nil with a reason when OSC
    /// cannot carry it; nothing has been sent at that point.
    private func parameterTarget(_ params: [String: String], requireValue: Double?) -> (ParameterTarget?, String) {
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let insert = params["insert"].flatMap(Int.init), insert >= 0, insert < Self.insertSlotCount,
              let plugin = params["plugin"].flatMap(OSCPluginTarget.init(requested:)),
              let param = params["param"]?.trimmingCharacters(in: .whitespacesAndNewlines), !param.isEmpty else {
            return (nil, "track, insert 0…11, plugin and param are required")
        }
        if PluginParamIndexMaps.pageAccessUnverified(plugin) {
            return (nil, "\(plugin.name) has no measured OSC parameter pages (page access unverified)")
        }
        let paramKey = plugin.pluginID.flatMap { VerifiedPluginCatalog.canonicalParamKey(pluginID: $0, alias: param) }
        let spec = plugin.pluginID.flatMap { id in paramKey.flatMap { host.parameterSpec(id, $0) } }
        let unit = params["unit"]
        let mode: ParameterMode
        if unit == Self.controlUnit {
            if let value = requireValue, !(0...1).contains(value) {
                return (nil, "an \(Self.controlUnit) value is 0…1")
            }
            mode = .control
        } else if let entry = OSCParameterTable.entry(plugin: plugin.identity, param: param),
                  unit == entry.unit || (unit == nil && !Self.hasOwnRawUnit(plugin, paramKey)) {
            return (ParameterTarget(track: track, insert: insert, plugin: plugin, param: entry.key, paramKey: entry.key,
                                    mode: .measured(entry), names: [entry.surfaceName]), "")
        } else if let spec, (unit ?? spec.unit) == spec.unit {
            mode = .display(spec)
        } else if unit == nil, spec == nil, paramKey == nil {
            // A parameter outside the catalog is addressed by its surface control value only.
            if let value = requireValue, !(0...1).contains(value) {
                return (nil, "a parameter outside the catalog takes an \(Self.controlUnit) value 0…1")
            }
            mode = .control
        } else {
            return (nil, "the parameter has no display unit and tolerance OSC can read back; unit \(Self.controlUnit) (0…1) addresses its surface control")
        }
        var names = [param]
        if let id = plugin.pluginID, let paramKey {
            let display = VerifiedPluginCatalog.productionEntryLookup(id)?.parameters.first(where: { $0.id == paramKey })?.displayName
            names = OSCParameterNames.names(pluginID: id, paramKey: paramKey, displayName: spec?.displayName ?? display ?? param)
        }
        return (ParameterTarget(track: track, insert: insert, plugin: plugin, param: paramKey ?? param,
                                paramKey: paramKey, mode: mode, names: names), "")
    }

    /// The catalog states a number for this parameter that is not Logic's text (Compressor threshold in
    /// percent): without a unit the caller gets that one, from Accessibility, as before.
    private static func hasOwnRawUnit(_ plugin: OSCPluginTarget, _ paramKey: String?) -> Bool {
        guard let id = plugin.pluginID, let paramKey else { return false }
        return VerifiedPluginCatalog.productionEntryLookup(id)?.parameters.first { $0.id == paramKey }?.unit == "normalized"
    }

    /// Selects the track, proves the insert, focuses the plug-in and finds the parameter's slot.
    private func locate(_ operation: String, _ target: ParameterTarget, expectedTrackName: String?)
        async -> (selected: (name: String, number: Int), surfaceName: String, plugin: OSCPluginTarget, location: PluginParamIndexMap.Location)? {
        locateFailure = nil
        guard let selected = await selectTrack(index: target.track, expectedName: expectedTrackName) else {
            locateFailure = ("track_selection", selectionRefusal ?? "the selected track could not be proved to be track \(target.track)", [:])
            return nil
        }
        guard let surfaceName = await insertName(target.plugin, at: target.insert) else {
            locateFailure = ("insert_identity", "insert \(target.insert) is not the only \(target.plugin.identity) on '\(selected.name)'", [:])
            return nil
        }
        guard let plugin = await focusPlugin(target.plugin, insert: target.insert) else {
            locateFailure = ("plugin_focus", "the surface's plug-in focus could not be moved to insert \(target.insert)",
                             ["surface_plugin_name": await latestText("/3/pluginname") ?? NSNull()])
            return nil
        }
        guard let location = await findParameterSlot(names: target.names, pluginName: plugin.fullName(shown: surfaceName)) else {
            locateFailure = ("parameter_slot", slotSearchSummary(target.names),
                             ["osc_parameter_pages": slotSearch, "osc_slot_search_stop": slotSearchStop ?? NSNull()])
            return nil
        }
        return (selected, surfaceName, plugin, location)
    }

    /// The step `locate` stopped at: its name, a hint naming it, and what it observed.
    private var locateFailure: (step: String, hint: String, observed: [String: Any])?

    private func locateRefusal(_ operation: String) -> ChannelResult {
        guard let failure = locateFailure else {
            return refuse(operation, "the track, insert, plug-in focus or parameter slot could not be proved")
        }
        var extras: [String: Any] = ["operation": operation, "channel": ChannelID.osc.rawValue, "write_attempted": false,
                                     "osc_locate_step": failure.step]
        extras.merge(failure.observed) { _, new in new }
        return .notSent(HonestContract.encodeStateC(error: .surfaceNotApplicable,
                                                  hint: "\(failure.step): \(failure.hint)", extras: extras))
    }

    /// One line naming every page the slot search read, the names Logic sent for it, and why the
    /// search stopped.
    private func slotSearchSummary(_ names: [String]) -> String {
        let pages = slotSearch.map { page -> String in
            let number = page["page"].map { "\($0)" } ?? "?"
            let seen = (page["fresh_names"] as? [String]) ?? []
            return "page \(number): [\(seen.joined(separator: ", "))]"
        }
        return "no single surface parameter named \(names) was proved; read \(pages.isEmpty ? "no page" : pages.joined(separator: "; "))"
            + "; stopped: \(slotSearchStop ?? "unknown")"
    }

    private func setParameter(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.set_param_verified"
        let number = params["value"].flatMap(Double.init)
        let (resolved, reason) = parameterTarget(params, requireValue: number)
        guard let target = resolved else { return refuse(operation, reason) }
        var wanted: WantedValue?
        if case .measured(let entry) = target.mode {
            switch entry.wanted(number.map { $0 as Any } ?? params["value"] as Any) {
            case .success(let found): wanted = found
            case .failure(let refusal):
                return .error(HonestContract.encodeStateC(error: .invalidParams, hint: refusal.detail, extras: [
                    "operation": operation, "channel": ChannelID.osc.rawValue, "write_attempted": false, "param": entry.key, "unit": entry.unit]))
            }
        }
        guard let value = number ?? wanted?.control, value.isFinite else { return refuse(operation, "a finite value is required") }
        if let refusal = await preflight(operation, params, write: true) { return refusal }
        guard let selected = await selectTrack(index: target.track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, selectionRefusal ?? "the selected track could not be proved to be track \(target.track)")
        }
        guard let surfaceName = await insertName(target.plugin, at: target.insert) else {
            return refuse(operation, "insert \(target.insert) is not the only \(target.plugin.identity) on '\(selected.name)'")
        }
        guard let plugin = await focusPlugin(target.plugin, insert: target.insert) else {
            return refuse(operation, "the surface's plug-in focus could not be moved to insert \(target.insert)")
        }
        guard let location = await findParameterSlot(names: target.names, pluginName: plugin.fullName(shown: surfaceName)) else {
            locateFailure = ("parameter_slot", slotSearchSummary(target.names),
                             ["osc_parameter_pages": slotSearch, "osc_slot_search_stop": slotSearchStop ?? NSNull()])
            return locateRefusal(operation)
        }
        let identity: [String: Any] = [
            "track_index": target.track, "track_name": selected.name, "insert_index": target.insert,
            "insert": target.insert, "plugin_id": plugin.identity, "plugin_name": plugin.fullName(shown: surfaceName),
            "insert_bypassed": surfaceName.hasPrefix("*"), "param": target.param,
            "surface_parameter_page": location.page, "surface_parameter_slot": location.slot,
        ]
        let control = "/3/par\(location.slot)", display = "/3/value\(location.slot)"
        switch target.mode {
        case .measured(let entry):
            guard let wanted else { return refuse(operation, "the value could not be placed") }
            return await writeMeasured(operation, entry, wanted, location, name: await latestText("/3/parname\(location.slot)") ?? entry.surfaceName,
                                       plugin: .init(selected: selected, surfaceName: surfaceName, slotTarget: target.plugin, target: plugin, track: target.track, insert: target.insert, projectPath: params["project_expected_path"]),
                                       requested: params["value"] ?? "", identity: identity)
        case .display(let spec):
            return await drive(operation: operation, control: control, display: display,
                               target: value, tolerance: spec.tolerance, unit: spec.unit, identity: identity)
        case .control:
            return await writeControl(operation: operation, control: control, display: display, target: value, identity: identity)
        }
    }

    /// Writes a surface control value and reports it only from Logic's echo of that value, held
    /// through the latency bound and a quiet window.
    private func writeControl(operation: String, control: String, display: String, target: Double,
                              identity: [String: Any]) async -> ChannelResult {
        guard let start = await link.latest(control), let startValue = start.arguments.first?.number else {
            return refuse(operation, "Logic has not reported the current value of \(control)")
        }
        var base: [String: Any] = ["requested": target, "unit": Self.controlUnit, "tolerance": Self.controlEchoTolerance,
                                   "control_address": control, "display_address": display]
        if abs(startValue - target) <= Self.controlEchoTolerance, start.sequence > pageMark {
            base["observed_control"] = startValue
            base["observed_display"] = await latestText(display) ?? NSNull()
            base["no_op"] = true
            base["write_attempted"] = false
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base)))
        }
        func send(_ value: Double) async -> Double? {
            let before = await link.sequence()
            _ = await link.send(control, [.float(Float(value))])
            lastWriteAt = await link.milliseconds()
            guard await link.echo(control, after: before, timeoutMs: writeAnswerMs) != nil else {
                guard let slot = Self.parameterSlot(control) else { return nil }
                return await valueAfterSilentWrite(slot)?.control
            }
            await quiet(after: before)
            return await latestNumber(control)
        }
        guard let echoed = await send(target) else {
            return unconfirmed(operation, identity: identity,
                               detail: "Logic did not echo the value written to \(control)", extras: base)
        }
        guard abs(echoed - target) <= Self.controlEchoTolerance else {
            // Logic holds another value (a stepped parameter snapped, or something else moved it):
            // put the start value back and prove it from the echo.
            base["observed_control"] = echoed
            if let back = await send(startValue), abs(back - startValue) <= Self.controlEchoTolerance {
                return mismatch(operation, identity: identity, detail: "Logic holds \(echoed) after \(target) was written",
                                restored: true, extras: base)
            }
            return unconfirmed(operation, identity: identity,
                               detail: "Logic holds \(echoed) after \(target) was written; the start value could not be restored",
                               extras: base)
        }
        let now = await link.milliseconds()
        let remaining = lastWriteAt.map { host.latencyBoundMs - (now - $0) } ?? 0
        if remaining > 0 { await link.pause(milliseconds: remaining) }
        await quiet(after: await link.sequence())
        guard let held = await latestNumber(control), abs(held - target) <= Self.controlEchoTolerance else {
            return unconfirmed(operation, identity: identity, detail: "\(control) changed after the write was read back", extras: base)
        }
        base["observed_control"] = held
        base["observed_display"] = await latestText(display) ?? NSNull()
        base["write_attempted"] = true
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base)))
    }

    // MARK: - Reads from the echo cache

    /// A control and the text Logic shows for it, both as they arrived during this operation.
    ///
    /// Logic sends a value once and never repeats it, so a value it leaves out may be unchanged, or
    /// may have been lost: then the cache still holds another track's. A remembered value is never
    /// reported and never written over; Logic is made to send it again instead.
    struct ArrivedValue: Sendable, Equatable {
        /// Nil: only the text arrived.
        let control: Double?
        let display: String
        /// When the control arrived; nil: it did not.
        let controlReceivedAt: Date?
    }

    /// The value at these addresses if Logic sent its text after `mark`. The text decides.
    private func arrivedValue(_ control: String, _ display: String, since mark: UInt64) async -> ArrivedValue? {
        guard let shown = await link.latest(display), shown.sequence > mark,
              let text = shown.arguments.first?.text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        guard let echo = await link.latest(control), echo.sequence > mark, let number = echo.arguments.first?.number else {
            return ArrivedValue(control: nil, display: text, controlReceivedAt: nil)
        }
        return ArrivedValue(control: number, display: text, controlReceivedAt: echo.receivedAt)
    }

    /// The value of a page-3 parameter slot, number and text, as sent for the page shown since `pageMark`.
    ///
    /// A number Logic did not send counts as 0 right after a blank page, which had set it to 0 (LB-57).
    /// That holds only while a slot's number and text share a datagram, or the number could be lost
    /// alone. Measured on Logic 13.0: 751 datagrams with `/3/par` or `/3/value` never had the two
    /// apart, and a refreshed page of 14 to 16 values took at most 1716 of the about 3040 bytes.
    func arrivedParameter(_ slot: Int) async -> ArrivedValue? {
        guard let value = await arrivedValue("/3/par\(slot)", "/3/value\(slot)", since: pageMark) else { return nil }
        if value.control == nil {
            guard pageMark == blankedMark, await latestNumber("/3/par\(slot)") == 0 else { return nil }
        }
        // Only a parameter value sent for this operation proves a resumed link.
        // A cached snapshot, a replay or an unrelated transport packet cannot.
        if feedbackPending, pageMark >= operationStart { feedbackPending = false }
        return value.control != nil ? value : ArrivedValue(control: 0, display: value.display, controlReceivedAt: nil)
    }

    private func readRefusal(_ operation: String, status: String, detail: String) -> ChannelResult {
        .notSent(HonestContract.encodeStateC(
            error: .surfaceNotApplicable, hint: detail,
            extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "write_attempted": false,
                     "osc_read_status": status]))
    }

    private func getParameter(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.get_param_verified"
        let (resolved, reason) = parameterTarget(params, requireValue: nil)
        guard let target = resolved else { return refuse(operation, reason) }
        if let refusal = await preflight(operation, params, write: false) { return refusal }
        guard let found = await locate(operation, target, expectedTrackName: params["expected_track_name"]) else {
            return locateRefusal(operation)
        }
        let slot = found.location.slot
        let display = "/3/value\(slot)"
        guard let reading = await arrivedParameter(slot), let controlValue = reading.control else {
            return readRefusal(operation, status: "no_echo", detail: "Logic did not send \(display) during this read")
        }
        let observed: Any
        switch target.mode {
        case .measured(let entry):
            guard let value = entry.value(ofDisplay: reading.display) else {
                return readRefusal(operation, status: "no_echo", detail: "Logic shows '\(reading.display)' for \(entry.surfaceName), which is not one of its measured values")
            }
            observed = value
        case .control:
            observed = controlValue
        case .display:
            guard let number = OSCDisplayValue.number(reading.display) else {
                return readRefusal(operation, status: "no_echo", detail: "Logic has not reported a readable \(display)")
            }
            observed = number
        }
        let identity: [String: Any] = [
            "track_index": target.track, "track_name": found.selected.name, "insert_index": target.insert,
            "insert": target.insert, "plugin_id": found.plugin.identity, "plugin_name": found.plugin.fullName(shown: found.surfaceName),
            "insert_bypassed": found.surfaceName.hasPrefix("*"),
            "surface_parameter_page": found.location.page, "surface_parameter_slot": slot,
        ]
        return .success(HonestContract.encodeV2StateA(extras: [
            "operation": operation, "target_identity": identity, "param": target.param,
            "raw_unit": target.rawUnit, "observed_raw": observed, "observed_control": controlValue,
            "observed_display": reading.display, "parameter_read_status": "read",
            "observation_scope": "current_insert_parameter", "verify_source": "osc_echo",
            "echo_basis": "pushed", "write_attempted": false,
            "echo_age_ms": reading.controlReceivedAt.map { Int(Date().timeIntervalSince($0) * 1_000) as Any } ?? NSNull(),
        ]))
    }

    /// Every Channel EQ control on page 4: band, parameter, control and display addresses, unit.
    static var channelEQStateAddresses: [(band: String, parameter: String, control: String, display: String, unit: String)] {
        ChannelEQBandCatalog.parameters.compactMap { entry in
            guard let unit = entry.displayUnit,
                  let addresses = eqAddresses(band: entry.bandName, parameter: entry.parameterName) else { return nil }
            return (entry.bandName, entry.parameterName, addresses.control, addresses.display, unit)
        }
    }

    private func getChannelEQState(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.get_channel_eq_state_verified"
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let insert = params["insert"].flatMap(Int.init), insert >= 0,
              params["plugin"].flatMap(OSCPluginTarget.init(requested:)) == Self.channelEQTarget
                || params["plugin"].flatMap(VerifiedPluginCatalog.canonicalPluginID(from:)) == "logic.stock.effect.channel_eq" else {
            return refuse(operation, "a Channel EQ insert on a track is required")
        }
        if let refusal = await preflight(operation, params, write: false) { return refusal }
        guard let selected = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, selectionRefusal ?? "the selected track could not be proved to be track \(track)")
        }
        guard let surfaceName = await insertName(Self.channelEQTarget, at: insert) else {
            return refuse(operation, "insert \(insert) is not the only Channel EQ on '\(selected.name)'")
        }
        let mark = await link.sequence()
        await showPage(4, force: true)
        await quiet(after: mark)
        guard await latestText("/4/trackname") == selected.name,
              await pluginTrackAgrees(selected.number) else {
            return refuse(operation, "the Channel EQ page does not show '\(selected.name)'")
        }
        let rows = Self.channelEQStateAddresses
        let (values, missing) = await arrivedEQ(rows.map { ($0.control, $0.display) }, since: mark, selected: selected)
        guard missing.isEmpty else {
            return readRefusal(operation, status: "no_echo",
                               detail: "Logic did not send \(missing) during this read; " + Self.equalNeighbourEQ)
        }
        let bands = rows.map { row -> [String: Any] in
            ["band": row.band, "parameter": row.parameter, "unit": row.unit,
             "observed_control": values[row.display]?.control ?? NSNull(),
             "observed_display": values[row.display]?.display ?? NSNull(),
             "observed_value": values[row.display].flatMap { OSCDisplayValue.number($0.display) } ?? NSNull(),
             "echo_basis": "pushed"]
        }
        return .success(HonestContract.encodeV2StateA(extras: [
            "operation": operation, "verify_source": "osc_echo", "observation_scope": "channel_eq_insert_state",
            "target_identity": ["track_index": track, "track_name": selected.name, "insert_index": insert, "insert": insert,
                                "plugin_id": "logic.stock.effect.channel_eq", "insert_bypassed": surfaceName.hasPrefix("*")],
            "bands": bands, "write_attempted": false,
        ]))
    }

    /// The page-4 values Logic sent for the selected track since `mark`, and the displays it did not.
    ///
    /// No insert press blanks page 4; only a track step made on it does (LB-55). A neighbour without a
    /// Channel EQ blanks it all. One with its own hides what the two share, so the neighbour on the
    /// other side is tried as well; a value all of them share cannot be proved. A number that did
    /// not arrive stays unknown: this page is large enough that Logic may cut it in two.
    private func arrivedEQ(_ addresses: [(control: String, display: String)], since mark: UInt64,
                           selected: (name: String, number: Int)) async -> (values: [String: ArrivedValue], missing: [String]) {
        var values: [String: ArrivedValue] = [:]
        for address in addresses {
            values[address.display] = await arrivedValue(address.control, address.display, since: mark)
        }
        guard addresses.contains(where: { values[$0.display] == nil }), let headers = await host.trackNames() else {
            return (values, addresses.map(\.display).filter { values[$0] == nil })
        }
        if originTrackNumber == nil { originTrackNumber = await latestNumber("/3/track#").map { Int($0) } }
        for (away, back, exists) in [("/4/track+", "/4/track-", selected.number < headers.count),
                                     ("/4/track-", "/4/track+", selected.number > 1)] {
            guard exists, addresses.contains(where: { values[$0.display] == nil }) else { continue }
            guard await press(away, onPage: 4, waitingFor: "/4/trackname", readOnPage: 4, mustMove: true) != nil else { break }
            guard let returned = await press(back, onPage: 4, waitingFor: "/4/trackname", readOnPage: 4, mustMove: true),
                  await latestText("/4/trackname") == selected.name else { return ([:], addresses.map(\.display)) }
            for address in addresses {
                if let value = await arrivedValue(address.control, address.display, since: returned) {
                    values[address.display] = value
                } else if let known = values[address.display], await latestText(address.display) != known.display {
                    // It changed under the round trip, or its answer was lost: what arrived before is not proved now.
                    values[address.display] = nil
                }
            }
        }
        return (values, addresses.map(\.display).filter { values[$0] == nil })
    }

    // MARK: - Parameter plan (dry run against the index map)

    private func planParameterChanges(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.plan_parameter_changes"
        guard let raw = params["changes"],
              let changes = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [Any], !changes.isEmpty else {
            return refuse(operation, "changes must be a non-empty JSON array")
        }
        var probe = params
        probe["param"] = "-"
        let (resolved, reason) = parameterTarget(probe, requireValue: nil)
        guard let base = resolved else { return refuse(operation, reason) }
        if let refusal = await preflight(operation, params, write: false) { return refusal }
        guard let selected = await selectTrack(index: base.track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, selectionRefusal ?? "the selected track could not be proved to be track \(base.track)")
        }
        guard let surfaceName = await insertName(base.plugin, at: base.insert) else {
            return refuse(operation, "insert \(base.insert) is not the only \(base.plugin.identity) on '\(selected.name)'")
        }
        guard let plugin = await focusPlugin(base.plugin, insert: base.insert) else {
            return refuse(operation, "the surface's plug-in focus could not be moved to insert \(base.insert)")
        }
        guard let walk = await walkAllPages(pluginName: plugin.fullName(shown: surfaceName)) else {
            return refuse(operation, "the plug-in's parameter pages could not be read in full")
        }
        var entries: [[String: Any]] = []
        var seen: [String: Int] = [:]
        for (index, request) in changes.enumerated() {
            var row: [String: Any] = ["request_index": index, "requested": request]
            guard let fields = request as? [String: Any], let param = fields["param"] as? String,
                  !param.trimmingCharacters(in: .whitespaces).isEmpty else {
                row["status"] = "invalid_request"; entries.append(row); continue
            }
            var single = params
            single["param"] = param
            single["unit"] = fields["unit"] as? String
            let value = (fields["value"] as? NSNumber).map(\.doubleValue)
            let (target, why) = parameterTarget(single, requireValue: value)
            // Report the name the caller sent; the catalog key, when it differs, goes alongside.
            row["param"] = param
            if let key = target?.param, key != param { row["param_key"] = key }
            guard let target, let value, value.isFinite else {
                row["status"] = "invalid_request"
                if !why.isEmpty { row["detail"] = why }
                entries.append(row); continue
            }
            row["raw_unit"] = target.rawUnit
            row["requested_value"] = value
            let key = PluginParamIndexMap.normalized(target.param)
            seen[key, default: 0] += 1
            switch walk.map.lookup(target.names) {
            case .unknown:
                row["status"] = "unknown_parameter"
            case .ambiguous(let locations):
                row["status"] = "ambiguous_parameter"
                row["surface_locations"] = locations.map { ["page": $0.page, "slot": $0.slot] }
            case .found(let location):
                row["surface_parameter_page"] = location.page
                row["surface_parameter_slot"] = location.slot
                guard let reading = walk.readings[location] else { row["status"] = "not_observed"; break }
                let before: Double?
                switch target.mode {
                case .control: before = reading.control
                case .measured: before = OSCDisplayValue.number(reading.display)
                case .display: before = OSCDisplayValue.number(reading.display)
                }
                guard let before else { row["status"] = "not_observed"; break }
                row["observed_before"] = before
                row["observed_display"] = reading.display
                row["delta"] = value - before
                let tolerance: Double
                if case .display(let spec) = target.mode { tolerance = spec.tolerance } else { tolerance = Self.controlEchoTolerance }
                row["status"] = abs(value - before) <= tolerance + 1e-9 ? "unchanged" : "change"
            }
            entries.append(row)
        }
        for index in entries.indices {
            if let param = entries[index]["param"] as? String, (seen[PluginParamIndexMap.normalized(param)] ?? 0) > 1 {
                entries[index]["status"] = "duplicate_parameter"
            }
        }
        let complete = entries.allSatisfy { ["change", "unchanged"].contains($0["status"] as? String ?? "") }
        let extras: [String: Any] = [
            "operation": operation, "complete": complete, "observation_scope": "requested_supported_subset",
            "atomic_snapshot": false, "application_authorized": false, "write_attempted": false,
            "verify_source": "osc_echo", "index_map_pages": walk.map.pageCount,
            "index_map_parameters": walk.map.parameterNames,
            "target_identity": ["track_index": base.track, "track_name": selected.name, "insert": base.insert,
                                "plugin_id": plugin.identity, "plugin_name": plugin.fullName(shown: surfaceName)],
            "entries": entries,
        ]
        return .success(complete ? HonestContract.encodeV2StateA(extras: extras)
            : HonestContract.encodeV2StateB(reason: .readbackUnavailable, extras: extras))
    }

    // Leave time for a page retry, a blank-and-refocus (two mustMove presses),
    // the outstanding inverse steps and editor/selection cleanup. Recheck on every move.
    func hasPageTime() async -> Bool {
        let settle = host.latencyBoundMs + host.quietMs
        let retry = host.pageSettleMs + host.echoTimeoutMs + settle
        let refresh = 2 * (2 * (4 * host.echoTimeoutMs + host.latencyBoundMs) + retry)
        let reserve = refresh + 2 * writeAnswerMs + retry + (undo.count + 1) * (settle + host.quietMs) + 5000
        return await link.milliseconds() < parameterDeadlineMs - reserve
    }

    /// Cancel adjacent inverse steps only when Logic answered with the expected page.
    func pageStep(_ forward: Bool, from page: Int) async -> UInt64? {
        let step = forward ? "/3/page+" : "/3/page-"
        guard let mark = await press(step, onPage: 3, waitingFor: "/3/page#", readOnPage: 3) else { return nil }
        guard await latestNumber("/3/page#") == Double(page + (forward ? 1 : -1)) else { return nil }
        if undo.last?.address == step { undo.removeLast() }
        else { undo.append((3, forward ? "/3/page-" : "/3/page+", "/3/page#")) }
        return mark
    }

    /// Reads every parameter page of the focused plug-in from page 1 on, recording the index map
    /// and each slot's value as Logic sent it for its page. `proof`: how the last page was proved;
    /// `stop`: why the walk ended before that. Nil when a page could not be proved.
    func walkAllPages(pluginName: String) async
        -> (map: PluginParamIndexMap, readings: [PluginParamIndexMap.Location: ArrivedValue], proof: String?, stop: String?)? {
        var mark = focusMark
        var map = PluginParamIndexMap(pluginName: pluginName)
        var readings: [PluginParamIndexMap.Location: ArrivedValue] = [:]
        let timeout = "parameter page deadline reached"
        let limit = "parameter page limit reached"
        for _ in 0..<Self.parameterPageLimit {
            guard let current = await latestNumber("/3/page#"), current > 1 else { break }
            guard await hasPageTime() else { return (map, readings, nil, timeout) }
            guard let moved = await pageStep(false, from: Int(current)) else { return nil }
            mark = moved
        }
        if let current = await latestNumber("/3/page#"), current > 1 { return (map, readings, nil, limit) }
        var proof: String?, stop: String?
        for number in 1...Self.parameterPageLimit {
            guard await hasPageTime() else { stop = timeout; break }
            pageMark = mark
            var page = await readPage()
            if !page.complete {
                guard await refreshPage() else { return nil }
                page = await readPage()
            }
            // Names decide which parameter a slot is: one that did not arrive voids the page.
            guard page.namesArrived else { return nil }
            map.record(page: number, names: page.names)
            for (slot, value) in page.values { readings[.init(page: number, slot: slot)] = value }
            if map.isLast(number) { proof = "clamped_overlap"; break }
            guard number < Self.parameterPageLimit else { stop = limit; break }
            guard await hasPageTime() else { stop = timeout; break }
            let beforeForward = await link.sequence()
            if let moved = await pageStep(true, from: number) { mark = moved; continue }
            // Measure on Logic: for exactly 16*N parameters, are both + attempts silent
            // only at N, with fresh page# N-1 and N on the following -/+ (LB-211)?
            guard number > 1, page.names[Self.parameterSlotCount] != nil,
                  await !isFresh("/3/page#", since: beforeForward),
                  await latestNumber("/3/page#") == Double(number) else { break }
            guard await hasPageTime() else { stop = timeout; break }
            guard await pageStep(false, from: number) != nil else { break }
            guard await hasPageTime() else { stop = timeout; break }
            if let returned = await pageStep(true, from: number - 1) {
                pageMark = returned
                proof = "silent_forward_confirmed_by_round_trip"
            }
            break
        }
        maps[PluginParamIndexMap.normalized(map.pluginName)] = map
        return (map, readings, proof, stop)
    }

    /// The shown parameter page as it arrived since `pageMark`. `complete`: every named slot came with
    /// its name and its value.
    private func readPage() async -> (names: [Int: String], values: [Int: ArrivedValue], namesArrived: Bool, complete: Bool) {
        var names: [Int: String] = [:], values: [Int: ArrivedValue] = [:], namesArrived = true
        for slot in 1...Self.parameterSlotCount {
            guard let name = await latestText("/3/parname\(slot)") else { continue }
            names[slot] = name
            if await !isFresh("/3/parname\(slot)", since: pageMark) { namesArrived = false }
            values[slot] = await arrivedParameter(slot)
        }
        return (names, values, namesArrived, namesArrived && values.count == names.count)
    }

    /// Makes Logic send the shown parameter page again, whole: focusing an empty insert slot blanks
    /// every name and value, and the plug-in comes back on the page it was left on (LB-57). False
    /// when the strip has no empty slot or Logic did not answer. Logic sends the name of a slot only when it
    /// changes, so an empty slot may never have been reported (LB-211): such a one is tried when none is known
    /// to be empty, and the blank page that must follow is the proof.
    func refreshPage() async -> Bool {
        guard let insert = focusedInsert, let name = await latestText("/3/pluginname") else { return false }
        let page = await latestNumber("/3/page#")
        var known: Int?, unreported: Int?
        for slot in 0..<Self.insertSlotCount where slot != insert && known == nil {
            if await link.latest("/3/insertname\(slot + 1)") == nil { unreported = unreported ?? slot }
            else if await latestText("/3/insertname\(slot + 1)") == nil { known = slot }
        }
        guard let empty = known ?? unreported else { return false }
        focusPressed = true
        guard await press(Self.insertEditAddress(empty), onPage: 3, waitingFor: "/3/pluginname", readOnPage: 3, mustMove: true) != nil
        else { return false }
        undo.append((3, Self.insertEditAddress(insert), "/3/pluginname"))
        // Nothing may be left standing, or the return would leave out what equals it.
        var blank = await latestText("/3/pluginname") == nil
        for slot in 1...Self.parameterSlotCount where blank {
            let name = await latestText("/3/parname\(slot)"), value = await latestText("/3/value\(slot)")
            blank = name == nil && value == nil
        }
        guard let mark = await press(Self.insertEditAddress(insert), onPage: 3, waitingFor: "/3/pluginname", readOnPage: 3, mustMove: true)
        else { return false }
        undo.removeLast()
        focusPressedAt = await link.milliseconds()
        guard blank, await latestText("/3/pluginname") == name, await latestNumber("/3/page#") == page else { return false }
        focusMark = mark
        pageMark = mark
        blankedMark = mark
        return true
    }

    /// Moves the surface's plug-in focus to insert `insert` (0-based) and proves it by the plug-in
    /// name Logic reports after the move. Logic 13's TouchOSC plug-in ignores `/2/slot±` (LB-39);
    /// page 3 selects the edited insert with the `mInsertEdit` grid, column 1, row 13-N for insert
    /// N in 1…12 — the same reversed rows as `insertbypass`.
    /// Returns what the plug-in is from here on: `target`, or for a name cut in the slot the full one.
    func focusPlugin(_ target: OSCPluginTarget, insert: Int) async -> OSCPluginTarget? {
        await showPage(3)
        focusedInsert = insert
        if let name = await latestText("/3/pluginname"), let plugin = await identified(target, insert: insert, as: name),
           await isFresh("/3/pluginname", since: trackMark) {
            focusMark = trackMark
            return plugin
        }
        let before = await link.sequence()
        if let mark = await press(Self.insertEditAddress(insert), onPage: 3, waitingFor: "/3/pluginname", readOnPage: 3) {
            focusMark = mark
            focusPressed = true
            focusPressedAt = await link.milliseconds()
            guard let name = await latestText("/3/pluginname"), await isFresh("/3/pluginname", since: mark) else { return nil }
            return await identified(target, insert: insert, as: name)
        }
        // Logic de-duplicates: re-selecting the insert already in focus resends no name, so the
        // name it last sent is still the focused one.
        focusMark = before
        guard let name = await latestText("/3/pluginname") else { return nil }
        return await identified(target, insert: insert, as: name)
    }

    /// A cut name proves less than a whole one, so there Logic must also mark this insert's cell as the edited one.
    private func identified(_ target: OSCPluginTarget, insert: Int, as focusedName: String) async -> OSCPluginTarget? {
        if target.matches(surfaceName: focusedName) { return target }
        guard await latestNumber(Self.insertEditAddress(insert)) == 1 else { return nil }
        var others: [String] = []
        for slot in 0..<Self.insertSlotCount where slot != insert {
            if let name = await latestText("/3/insertname\(slot + 1)") { others.append(name) }
        }
        return target.completed(by: focusedName, others: others)
    }

    /// The page-3 grid cell that makes insert `slot` (0-based) the edited plug-in.
    static func insertEditAddress(_ slot: Int) -> String {
        "/3/mInsertEdit/\(insertSlotCount - slot)/1"
    }

    /// Finds the one parameter slot named `names` on the focused plug-in. Names are read only from
    /// messages Logic sent after the last page move, once that page has finished arriving. A map
    /// learned earlier for this plug-in sends the walk straight to the page; the name is still
    /// proved there.
    private func findParameterSlot(names: [String], pluginName: String) async -> PluginParamIndexMap.Location? {
        let key = PluginParamIndexMap.normalized(Self.unbypassedName(pluginName))
        pageMark = focusMark
        slotSearch = []
        slotSearchStop = nil
        if case .found(let hint) = maps[key]?.lookup(names), let current = await latestNumber("/3/page#").map({ Int($0) }),
           current != hint.page {
            var now = current
            for _ in 0..<Self.parameterPageLimit {
                if now == hint.page { break }
                guard await hasPageTime() else { slotSearchStop = "parameter page deadline reached"; return nil }
                guard let mark = await pageStep(hint.page > now, from: now) else { break }
                pageMark = mark
                now += hint.page > now ? 1 : -1
            }
            if now == hint.page, await slotArrived(hint.slot, names: names) { return hint }
        }
        let wanted = Set(names.map(PluginParamIndexMap.normalized))
        // Names are read only after the last focus move: the previous plug-in's names do not count.
        for _ in 0..<Self.parameterPageLimit {
            guard let current = await latestNumber("/3/page#"), current > 1 else { break }
            guard await hasPageTime() else { slotSearchStop = "parameter page deadline reached"; return nil }
            guard let mark = await pageStep(false, from: Int(current)) else {
                slotSearchStop = "page- toward page 1 was not answered with /3/page# (page \(Int(current)))"
                return nil
            }
            pageMark = mark
        }
        var learned = maps[key] ?? PluginParamIndexMap(pluginName: pluginName)
        var refreshedPage: Int?
        var index = 0
        while index < Self.parameterPageLimit {
            guard await hasPageTime() else { slotSearchStop = "parameter page deadline reached"; return nil }
            var hits: [Int] = []
            var stale = false
            var pageNames: [Int: String] = [:]
            for slot in 1...Self.parameterSlotCount {
                guard let name = await latestText("/3/parname\(slot)") else { continue }
                let fresh = await isFresh("/3/parname\(slot)", since: pageMark)
                if fresh { pageNames[slot] = name }
                guard wanted.contains(PluginParamIndexMap.normalized(name)) else { continue }
                if fresh { hits.append(slot) } else { stale = true }
            }
            // A matching name that Logic did not send for this page may be the previous page's.
            // So may the value shown for it: both have to have arrived for this page.
            if hits.count == 1, await !slotArrived(hits[0], names: names) { stale = true }
            if stale {
                guard refreshedPage != index, await refreshPage() else {
                    slotSearchStop = "a matching name or its value on page \(index + 1) was not sent for that page"
                        + (refreshedPage == index ? ", also after the page was sent again" : " and the page could not be resent")
                    return nil
                }
                refreshedPage = index
                continue
            }
            let pageNumber = await latestNumber("/3/page#").map { Int($0) } ?? (index + 1)
            slotSearch.append([
                "page": pageNumber, "page_display": await latestText("/3/page#") ?? NSNull(),
                "fresh_names": pageNames.sorted { $0.key < $1.key }.map(\.value), "hits": hits,
            ])
            if !pageNames.isEmpty { learned.record(page: pageNumber, names: pageNames) }
            maps[key] = learned
            if hits.count == 1 { return .init(page: pageNumber, slot: hits[0]) }
            if hits.count > 1 { slotSearchStop = "page \(pageNumber) has \(hits.count) slots with the name"; return nil }
            if index == Self.parameterPageLimit - 1 { slotSearchStop = "page limit \(Self.parameterPageLimit) reached"; return nil }
            guard let mark = await pageStep(true, from: pageNumber) else {
                slotSearchStop = "page+ after page \(pageNumber) was not answered with /3/page# (last page, or Logic does not page this plug-in)"
                return nil
            }
            pageMark = mark
            index += 1
        }
        return nil
    }

    /// Logic sent this slot's name, one of `names`, and its value for the page shown since `pageMark`.
    private func slotArrived(_ slot: Int, names: [String]) async -> Bool {
        guard let name = await latestText("/3/parname\(slot)"), await isFresh("/3/parname\(slot)", since: pageMark),
              names.contains(where: { PluginParamIndexMap.normalized($0) == PluginParamIndexMap.normalized(name) }) else { return false }
        return await arrivedParameter(slot) != nil
    }

    /// Test seam: the index map learned for a plug-in, by its surface name.
    func learnedMap(_ pluginName: String) -> PluginParamIndexMap? {
        maps[PluginParamIndexMap.normalized(Self.unbypassedName(pluginName))]
    }

    // MARK: - Insert bypass

    private func setBypass(_ params: [String: String]) async -> ChannelResult {
        let operation = "plugins.set_bypass_verified"
        guard let slot = params["slot"].flatMap(Int.init), (0..<Self.insertSlotCount).contains(slot),
              let desired = params["bypassed"].flatMap(Bool.init) else {
            return refuse(operation, "slot 0…11 and a Boolean bypassed are required")
        }
        if let refusal = await preflight(operation, params, write: false, project: false) { return refusal }
        guard let strip = await host.boundStrip() else {
            return refuse(operation, "the bound Mixer strip's name and inserts could not be read")
        }
        guard let selected = await selectTrack(index: nil, expectedName: strip.name) else {
            return refuse(operation, selectionRefusal ?? "the selected track could not be proved to be '\(strip.name)'")
        }
        // The surface's insert names must equal the Mixer strip's, slot for slot: that ties the
        // surface's insert numbering to the physical slot the caller named.
        for index in 0..<Self.insertSlotCount {
            let surface = await latestText("/3/insertname\(index + 1)").map(Self.unbypassedName) ?? ""
            guard surface == (strip.inserts[index] ?? "") else {
                return refuse(operation, "the surface's inserts on '\(selected.name)' differ from the Mixer strip's at slot \(index)")
            }
        }
        guard strip.inserts[slot] != nil else {
            return refuse(operation, "slot \(slot) on '\(selected.name)' is empty")
        }
        let address = Self.insertBypassAddress(slot: slot)
        guard let active = await latestNumber(address) else {
            return refuse(operation, "the bypass state of slot \(slot) has not been reported by Logic")
        }
        // The press toggles, so a remembered state would turn it the wrong way.
        if await !isFresh(address, since: trackMark) {
            guard let shown = await host.boundBypass()?[slot], shown == (active < 0.5) else {
                return refuse(operation, "slot \(slot)'s bypass state did not arrive during this operation and the Mixer does not show the same")
            }
        }
        let identity: [String: Any] = ["track_name": selected.name, "slot": slot, "plugin_name": strip.inserts[slot] ?? ""]
        if (active < 0.5) == desired {
            // Only a state Logic sent during this operation proves the no-op.
            guard await isFresh(address, since: trackMark) else {
                return refuse(operation, "slot \(slot)'s bypass state was not reported during this operation")
            }
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: [
                "bypassed": desired, "no_op": true, "write_attempted": false,
            ])))
        }
        let others = await bypassStates(excluding: slot)
        let before = await link.sequence()
        _ = await link.send(address, [.float(1)])
        let echo = await link.echo(address, after: before, timeoutMs: host.echoTimeoutMs * 2)
        // Let every message the press caused arrive before anything is compared.
        await quiet(after: before)
        guard echo != nil, let now = await latestNumber(address) else {
            // The press may still land. Trying Accessibility now could toggle it a second time.
            return unconfirmed(operation, identity: identity,
                               detail: "Logic did not echo the bypass of slot \(slot); the press may still take effect")
        }
        let changed = await bypassStates(excluding: slot).filter { others[$0.key] != $0.value }.keys.sorted()
        guard changed.isEmpty else {
            return .error(HonestContract.encodeStateC(error: .unexpectedSideEffect,
                hint: "other insert slots changed while slot \(slot) was pressed: \(changed)",
                extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "target_identity": identity,
                         "write_attempted": true, "fallback_unsafe": true]))
        }
        guard (now < 0.5) == desired else {
            if (now < 0.5) == (active < 0.5) {
                // Logic reports the state it had before.
                return mismatch(operation, identity: identity, detail: "slot \(slot) stayed \(now)", restored: true)
            }
            return unconfirmed(operation, identity: identity, detail: "slot \(slot) reported \(now)")
        }
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: [
            "bypassed": desired, "observed_active": now, "write_attempted": true,
        ])))
    }

    /// Physical insert slot `slot` (0-based; surface insert `slot + 1`) is column `12 - slot` of
    /// the surface's bypass grid: insert 1 echoes as `/3/insertbypass/12/1`.
    static func insertBypassAddress(slot: Int) -> String {
        "/3/insertbypass/\(insertSlotCount - slot)/1"
    }

    private func bypassStates(excluding slot: Int) async -> [Int: Double] {
        var states: [Int: Double] = [:]
        for other in 0..<Self.insertSlotCount where other != slot {
            states[other] = await latestNumber(Self.insertBypassAddress(slot: other)) ?? -1
        }
        return states
    }

    // MARK: - Target proof

    /// Selects the track named `expectedName` (or the header name at `index`) by stepping the
    /// surface's selection. A position counts only when Logic sent the track name after that step
    /// and it is the header at the track number Logic reports with it. The name must be unique
    /// among the Arrange headers so a name match is the track itself.
    func selectTrack(index: Int?, expectedName: String?) async -> (name: String, number: Int)? {
        guard let headers = await host.trackNames() else { return nil }
        let name: String
        if let index {
            guard let header = headers[index] else { return nil }
            if let expectedName, expectedName != header { return nil }
            name = header
        } else {
            guard let expectedName else { return nil }
            name = expectedName
        }
        guard headers.values.filter({ $0 == name }).count == 1,
              let wantedNumber = headers.first(where: { $0.value == name }).map({ $0.key + 1 }) else { return nil }
        func landed(since mark: UInt64) async -> Bool {
            guard await latestText("/3/trackname") == name, await isFresh("/3/trackname", since: mark),
                  let number = await latestNumber("/3/track#").map({ Int($0) }) else { return false }
            return number == wantedNumber && headers[number - 1] == name
        }
        let mark = await link.sequence()
        await showPage(3, force: true)
        await quiet(after: mark)
        // A newly connected surface gets no answer to its first page messages (LB-53): send the page
        // until Logic names a track.
        let readyBy = await link.milliseconds() + host.surfaceReadyMs
        while await latestNumber("/3/track#") == nil, await link.milliseconds() < readyBy {
            await showPage(3, force: true)
            await quiet(after: await link.sequence())
        }
        guard var current = await latestNumber("/3/track#").map({ Int($0) }) else {
            selectionRefusal = "surface not ready: Logic has not reported a track to the OSC surface yet; retry in a few seconds"
            return nil
        }
        if await landed(since: operationStart) { return (name, wantedNumber) }
        if originTrackNumber == nil { originTrackNumber = current }
        /// One step that has to move: the headers say there is a track on that side.
        func step(_ direction: Int) async -> UInt64? {
            let (address, inverse) = direction > 0 ? ("/3/track+", "/3/track-") : ("/3/track-", "/3/track+")
            guard let stepMark = await press(address, onPage: 3, waitingFor: "/3/track#", readOnPage: 3, mustMove: true) else {
                selectionRefusal = "Logic did not answer a track step on its OSC surface, also after its page was sent again"
                return nil
            }
            undo.append((3, inverse, "/3/track#"))
            return stepMark
        }
        if current == wantedNumber {
            // Already there, but Logic does not resend what it sent before: step to a neighbour and
            // back so the name arrives fresh.
            guard headers.count > 1 else {
                selectionRefusal = "Logic does not resend the name of a project's only track"
                return nil
            }
            let away = current < headers.count ? 1 : -1
            guard await step(away) != nil, let back = await step(-away) else { return nil }
            guard await landed(since: back) else { return nil }
            // Both steps have already been reversed. Keep the origin and AX
            // selection checks, without stepping away and back a second time.
            undo.removeLast(2)
            return (name, wantedNumber)
        }
        for _ in 0..<headers.count {
            guard let stepMark = await step(wantedNumber > current ? 1 : -1) else { return nil }
            if await landed(since: stepMark) { return (name, wantedNumber) }
            guard let now = await latestNumber("/3/track#").map({ Int($0) }), now != wantedNumber else { return nil }
            current = now
        }
        return nil
    }

    /// The surface's insert at `insert` (0-based physical slot = surface insert `insert + 1`)
    /// shows `target`, and no other insert does. Returns the name as shown (a bypassed insert
    /// carries a `*` prefix), or nil.
    func insertName(_ target: OSCPluginTarget, at insert: Int) async -> String? {
        guard insert < Self.insertSlotCount else { return nil }
        await showPage(3)
        var matches: [Int] = []
        var shown: String?
        for slot in 0..<Self.insertSlotCount {
            if let name = await latestText("/3/insertname\(slot + 1)"), target.matches(surfaceName: name) {
                matches.append(slot)
                if slot == insert { shown = name }
            }
        }
        return matches == [insert] ? shown : nil
    }

    /// Facts every operation proves before it sends anything: one Logic Pro, version 13, and the
    /// expected project saved and in front. A write also needs the duplicate-applyback mode.
    func preflight(_ operation: String, _ params: [String: String], write: Bool,
                           project: Bool = true) async -> ChannelResult? {
        let logic = host.logicInstances()
        guard logic.count > 0 else { return refuse(operation, "Logic Pro is not running") }
        guard logic.count == 1 else {
            return refuse(operation, "\(logic.count) Logic Pro processes are running; the surface cannot prove which one it drives")
        }
        guard Self.supportsLogicVersion(logic.version) else {
            return refuse(operation, "The OSC address map is verified only on Logic Pro 13. Sending to an unverified address could toggle another control. Detected version is \(logic.version ?? "unknown").")
        }
        // The Accessibility channel reports these refusals in their canonical form.
        if write, params["mode"] != "duplicate_applyback" { return refuse(operation, "mode not proved for OSC") }
        guard project else { return nil }
        guard let expected = params["project_expected_path"], !expected.isEmpty else {
            return refuse(operation, "project path not given")
        }
        guard let observed = await host.frontDocumentPath(), !observed.isEmpty else {
            return refuse(operation, "the front project is unsaved or untitled, so it cannot be proved to be \(expected)")
        }
        guard AppleScriptChannel.projectPathsMatch(expected, observed) else {
            return refuse(operation, "the front project is not \(expected) (another window or project is in front)")
        }
        return nil
    }

    static func supportsLogicVersion(_ version: String?) -> Bool {
        LogicProSupport.major(version) == 13
    }

    /// Logic Pro processes alive in the kernel table, by every known bundle ID.
    @Sendable static func runningLogicInstances() -> (count: Int, version: String?) {
        var pids: Set<pid_t> = []
        for variant in LogicProTarget.knownVariants {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: variant.bundleID)
            where ProcessUtils.pid(app.processIdentifier, runsBundle: variant.bundleID) {
                pids.insert(app.processIdentifier)
            }
        }
        guard pids.count == 1, let pid = pids.first else { return (pids.count, nil) }
        return (1, ProcessUtils.logicHostObservation(pid: pid)?.logicVersion)
    }

    // MARK: - Closed-loop write

    private enum Probe {
        /// Logic echoed the control value that was sent; `display` is the display after it
        /// (`echoed` false when Logic did not resend it because it did not change).
        case reading(text: String, value: Double, echoed: Bool)
        /// No echo of the sent control value: the write's effect is unknown.
        case unconfirmed
        /// Logic reported a control value that was not sent: something else moved it.
        case conflict(Double)
    }

    /// Moves `control` (0…1) until Logic's `display` reads `target` within `tolerance`.
    // Logic packs occupied sends on page 3. Only one occupied slot gives an
    // unambiguous mapping without navigating a menu or changing selection.
    struct SendBinding {
        let name: String
        let number: Int
        let slots: [SendSlotObservation]
        let ordinal: Int
        let destination: String
    }

    private func heldSend(_ binding: SendBinding) async -> SendSlotObservation? {
        guard let strip = await host.boundSends(), strip.name == binding.name, strip.track == binding.number - 1,
              let headers = await host.trackNames(), headers[binding.number - 1] == binding.name,
              headers.values.filter({ $0 == binding.name }).count == 1,
              await latestText("/3/trackname") == binding.name,
              await latestNumber("/3/track#") == Double(binding.number),
              let destination = await link.latest("/3/sendname1")?.arguments.first?.text,
              destination == binding.destination ||
                  (destination.isEmpty && AXLocalePolicy.stereoOutputLabel.matches(binding.destination, mode: .exactStrict)),
              let index = strip.slots.firstIndex(where: { $0.ordinal == binding.ordinal }) else { return nil }
        var normalized = strip.slots
        guard binding.slots.indices.contains(index) else { return nil }
        normalized[index].levelRaw = binding.slots[index].levelRaw
        normalized[index].levelDescription = binding.slots[index].levelDescription
        guard normalized == binding.slots else { return nil }
        return strip.slots[index]
    }

    private func sendLevel(_ params: [String: String]) async -> ChannelResult {
        let op = "mixer.set_send_level_verified"
        guard AccessibilityChannel.sendLevelChangeObserver == nil else {
            return refuse(op, "The send change needs the physical AX effect for recovery")
        }
        if let stop = await preflight(op, params, write: false, project: false) { return stop }
        guard Set(params.keys) == ["ordinal", "level_db", "expected_current"],
              let ordinal = params["ordinal"].flatMap(Int.init), ordinal >= 0,
              let target = params["level_db"].flatMap(AccessibilityChannel.level), target.isFinite,
              let expected = params["expected_current"].flatMap(AccessibilityChannel.level),
              let strip = await host.boundSends(), !strip.name.isEmpty,
              let slot = strip.slots.first(where: { $0.ordinal == ordinal }),
              slot.state == .occupiedUnknownDestination || slot.state == .occupiedKnownDestination,
              strip.slots.filter({ $0.state != .observedEmpty }) == [slot],
              slot.levelRaw?.isFinite == true, slot.levelDescription.flatMap(AccessibilityChannel.level) == expected,
              let destination = slot.destinationDisplay, !destination.isEmpty,
              let index = strip.track, let headers = await host.trackNames(), headers[index] == strip.name,
              headers.values.filter({ $0 == strip.name }).count == 1
        else { return refuse(op, "No unique held send at the expected level") }
        if let stop = AccessibilityChannel.levelBetweenSteps(target, on: .send, extras: ["operation": op]) { return stop }
        let binding = SendBinding(name: strip.name, number: index + 1, slots: strip.slots,
                                  ordinal: ordinal, destination: destination)
        await showPage(3, force: true)
        await quiet(after: trackMark)
        for field in ["/3/trackname", "/3/track#", "/3/sendname1", "/3/sendlevel1", "/3/sendval1"] {
            guard await isFresh(field, since: trackMark) else { return refuse(op, "Missing page echo for " + field) }
        }
        guard await heldSend(binding) == slot, await latestNumber("/3/sendval1") == expected,
              let norm = await latestNumber("/3/sendlevel1"), (0...1).contains(norm)
        else { return refuse(op, "Send page disagrees with held strip") }
        let identity: [String: Any] = ["track_name": strip.name, "send_ordinal": ordinal, "destination": destination]
        let result = await drive(operation: op, control: "/3/sendlevel1", display: "/3/sendval1",
                                 target: target, tolerance: 0, unit: "dB", identity: identity, binding: binding)
        guard result.isSuccess else { return result }
        guard let after = await heldSend(binding), let raw = after.levelRaw, raw.isFinite,
              after.levelDescription.flatMap(AccessibilityChannel.level) == target,
              await latestNumber("/3/sendval1") == target else {
            return unconfirmed(op, identity: identity, detail: "Mixer did not confirm the send level")
        }
        return .success(Self.merging(["level_db": AccessibilityChannel.levelText(target), "level_raw": raw,
                                      "changed": target != expected, "send_ordinal": ordinal], into: result.message))
    }

    /// Starts from the current position and widens its step, so the parameter is never thrown to
    /// an extreme it does not need to reach.
    func drive(operation: String, control: String, display: String, target: Double,
                       tolerance: Double, unit: String, identity: [String: Any], binding: SendBinding? = nil) async -> ChannelResult {
        guard let startNorm = await latestNumber(control),
              let startText = await latestText(display),
              let startValue = OSCDisplayValue.number(startText) else {
            return refuse(operation, "Logic has not reported the current value of \(display)")
        }
        func within(_ value: Double) -> Bool { abs(value - target) <= tolerance + 1e-9 }
        var base: [String: Any] = [
            "requested": target, "unit": unit, "tolerance": tolerance,
            "control_address": control, "display_address": display,
        ]
        let startIsFresh = await isFresh(display, since: trackMark)
        if within(startValue), startIsFresh {
            base["observed_display"] = startText
            base["observed_value"] = startValue
            base["observed_control"] = startNorm
            base["no_op"] = true
            base["write_attempted"] = false
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base)))
        }

        closestReading = nil
        let original = binding.flatMap { send in send.slots.first(where: { $0.ordinal == send.ordinal }) }
        let progress = OSAllocatedUnfairLock(initialState: (lostBinding: false, attempted: false, slot: original, norm: startNorm))
        func probe(_ norm: Double) async -> Probe {
            // A lost binding also disallows diagnostic probes and rollback on that slot.
            if progress.withLock({ $0.lostBinding }) { return .unconfirmed }
            if let binding {
                let expected = progress.withLock { $0 }
                guard let slot = expected.slot, await heldSend(binding) == slot,
                      await latestNumber(control) == expected.norm,
                      let level = slot.levelDescription.flatMap(AccessibilityChannel.level),
                      await latestNumber(display) == level else {
                    progress.withLock { $0.lostBinding = true }
                    return .unconfirmed
                }
            }
            let sent = Self.landing(control, min(1, max(0, norm)))
            if Self.steppedControls[control] != nil, let held = await latestNumber(control),
               abs(held - sent) <= Self.controlEchoTolerance {
                // Already on that step: Logic would answer nothing, and what it last sent stands.
                guard let text = await latestText(display), let value = OSCDisplayValue.number(text) else { return .unconfirmed }
                return .reading(text: text, value: value, echoed: await isFresh(display, since: trackMark))
            }
            let before = await link.sequence()
            // No retry or inverse until this send is confirmed by both OSC and the held strip.
            progress.withLock { $0.attempted = true; $0.slot = nil }
            _ = await link.send(control, [.float(Float(sent))])
            lastWriteAt = await link.milliseconds()
            // This write's own echo: the control value it sent, received after it.
            let deadline = await link.milliseconds() + (Self.parameterSlot(control) == nil ? host.echoTimeoutMs : writeAnswerMs)
            var echoed = false
            while await link.milliseconds() < deadline {
                if let echo = await link.latest(control), echo.sequence > before, let value = echo.arguments.first?.number {
                    if abs(value - sent) <= Self.controlEchoTolerance { echoed = true; break }
                }
                await link.pause(milliseconds: 5)
            }
            if !echoed {
                guard let slot = Self.parameterSlot(control), let read = await valueAfterSilentWrite(slot),
                      let value = OSCDisplayValue.number(read.display) else { return .unconfirmed }
                guard abs(read.control - sent) <= Self.controlEchoTolerance else { return .conflict(read.control) }
                closestReading = read.display
                return .reading(text: read.display, value: value, echoed: true)
            }
            await quiet(after: before)
            guard let now = await latestNumber(control) else { return .unconfirmed }
            guard abs(now - sent) <= Self.controlEchoTolerance else { return .conflict(now) }
            guard let text = await latestText(display), let value = OSCDisplayValue.number(text) else { return .unconfirmed }
            if let binding {
                guard now == Double(Float(sent)), let slot = await heldSend(binding),
                      slot.levelRaw?.isFinite == true,
                      slot.levelDescription.flatMap(AccessibilityChannel.level) == value,
                      await latestNumber(control) == now, await latestNumber(display) == value else { return .unconfirmed }
                progress.withLock { $0.slot = slot; $0.norm = now }
            }
            let fresh = await isFresh(display, since: before)
            if fresh { closestReading = text }
            return .reading(text: text, value: value, echoed: fresh)
        }
        func fail(_ detail: String) async -> ChannelResult {
            if progress.withLock({ $0.lostBinding && !$0.attempted }) {
                return refuse(operation, "Lost the physical send binding before writing")
            }
            // Put the control back where it was and prove it from the display.
            if case .reading(let text, _, _) = await probe(startNorm), text == startText {
                return mismatch(operation, identity: identity, detail: detail, restored: true, extras: base)
            }
            return unconfirmed(operation, identity: identity, detail: detail + "; the start value could not be restored",
                               extras: base)
        }
        func read(_ norm: Double) async -> (text: String, value: Double, echoed: Bool)? {
            switch await probe(norm) {
            case .reading(let text, let value, let echoed): return (text, value, echoed)
            case .unconfirmed, .conflict: return nil
            }
        }
        func abort(_ norm: Double) async -> ChannelResult {
            // One more probe tells a lost echo from an outside change; neither is a success.
            if case .conflict(let other) = await probe(norm) {
                return unconfirmed(operation, identity: identity,
                                   detail: "\(control) was moved to \(other) by something other than this write", extras: base)
            }
            let last = await link.latest(control)
            return await fail("Logic did not echo the value written to \(control) "
                + "(last control report \(last?.arguments.first?.number.map { String($0) } ?? "none"), sequence \(last?.sequence ?? 0))")
        }

        if within(startValue), !startIsFresh {
            // The cached value already matches but Logic did not send it during this call: nudge the
            // control away and back so Logic reports it fresh, then decide from that report.
            let nudge = Self.steppedControls[control].map { 1 / $0 } ?? 0.01
            let away = startNorm + nudge <= 1 ? startNorm + nudge : startNorm - nudge
            guard await read(away) != nil else { return await abort(away) }
            guard let back = await read(startNorm) else { return await abort(startNorm) }
            if back.echoed, within(back.value) {
                return await confirm(operation, identity, base, control: control, norm: startNorm, display: display,
                                     text: back.text, value: back.value)
            }
        }

        // Direction: the smallest step that changes the display.
        var rising: Bool?
        for delta in [0.01, 0.04, 0.15] {
            let signed = startNorm + delta <= 1 ? delta : -delta
            guard let reading = await read(startNorm + signed) else { return await abort(startNorm + signed) }
            if reading.value != startValue {
                rising = (reading.value > startValue) == (signed > 0)
                break
            }
        }
        guard let rising else { return await fail("\(display) did not move") }
        let upward = (target > startValue) == rising

        // Widen from the start until the target lies between two readings.
        var low = (norm: startNorm, value: startValue)
        var high: (norm: Double, value: Double)?
        var stepSize = 0.02
        while high == nil {
            let next = min(1, max(0, low.norm + (upward ? stepSize : -stepSize)))
            guard let reading = await read(next) else { return await abort(next) }
            if reading.echoed, within(reading.value) {
                return await confirm(operation, identity, base, control: control, norm: next, display: display, text: reading.text, value: reading.value)
            }
            if (reading.value - target).sign != (low.value - target).sign {
                high = (next, reading.value)
            } else if next == 0 || next == 1 {
                return await fail("\(target) \(unit) is outside the range Logic reports")
            } else {
                low = (next, reading.value)
                stepSize *= 2
            }
        }
        guard var high else { return await fail("no bracket") }
        for _ in 0..<24 {
            let mid = (low.norm + high.norm) / 2
            guard let reading = await read(mid) else { return await abort(mid) }
            if reading.echoed, within(reading.value) {
                return await confirm(operation, identity, base, control: control, norm: mid, display: display, text: reading.text, value: reading.value)
            }
            if (reading.value - target).sign == (low.value - target).sign {
                low = (mid, reading.value)
            } else {
                high = (mid, reading.value)
            }
            if abs(high.norm - low.norm) < 1e-6 { break }
        }
        return await fail("closest reading \(closestReading ?? "none") does not match \(target) \(unit)")
    }

    /// The reading is accepted only if, once everything the last write can still cause has
    /// arrived (the latency bound, then a quiet window), Logic still holds the control value written
    /// and the display read. A display that was an earlier write's late echo is replaced by this
    /// write's own by then; an outside change in between is a conflict.
    private func confirm(_ operation: String, _ identity: [String: Any], _ base: [String: Any],
                         control: String, norm: Double, display: String, text: String, value: Double) async -> ChannelResult {
        let now = await link.milliseconds()
        let remaining = lastWriteAt.map { host.latencyBoundMs - (now - $0) } ?? 0
        if remaining > 0 { await link.pause(milliseconds: remaining) }
        await quiet(after: await link.sequence())
        guard let held = await latestNumber(control), abs(held - Self.landing(control, norm)) <= Self.controlEchoTolerance,
              await latestText(display) == text else {
            return unconfirmed(operation, identity: identity,
                               detail: "\(control) changed after the write was read back", extras: base)
        }
        var extras = base
        extras["observed_display"] = text
        extras["observed_value"] = value
        extras["observed_control"] = held
        extras["write_attempted"] = true
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: extras)))
    }

    // MARK: - Surface state

    /// Presses `address` on `onPage`, waits for Logic's echo of `waitingFor` (sent after the press)
    /// on `readOnPage` and then for a quiet window. Returns the press's sequence mark, or nil when
    /// Logic did not answer: the press moved nothing.
    /// `mustMove`: the press is known to change what Logic shows, so it is waited for longer.
    ///
    /// Logic drops its surface page when it comes to the front and ignores presses until a page is
    /// sent again; an ignored press never lands later (LB-50). A press that had to move, any press after
    /// such a switch, and a parameter page step are therefore repeated once after sending the page: 13.0.1
    /// ignored one page step while Logic stayed in front (#955), and a step past the last page moves nothing.
    func press(_ address: String, onPage: Int, waitingFor: String, readOnPage: Int,
               mustMove: Bool = false) async -> UInt64? {
        await showPage(onPage)
        if address.hasSuffix("/track+") || address.hasSuffix("/track-") { await noteTrackStep() }
        let mark = await link.sequence()
        // A parameter page answers within 37 ms; past the last one there is no answer to wait for.
        let echoWait = mustMove ? host.echoTimeoutMs * 4 + host.latencyBoundMs
            : waitingFor == "/3/page#" ? writeAnswerMs : host.echoTimeoutMs
        var (answered, pressedAt) = await pressOnce(address, onPage: onPage, waitingFor: waitingFor, readOnPage: readOnPage,
                                                    after: mark, timeoutMs: echoWait)
        if !answered, mustMove || waitingFor == "/3/page#" || (!logicWasFrontAtPage && logicIsFront()) {
            await showPage(onPage, force: true)
            // Whatever the page brought in belongs to the first press: it had landed after all.
            answered = (await link.latest(waitingFor)?.sequence ?? 0) > mark
            if !answered {
                (answered, pressedAt) = await pressOnce(address, onPage: onPage, waitingFor: waitingFor, readOnPage: readOnPage,
                                                        after: mark, timeoutMs: echoWait)
            }
        }
        guard answered else {
            if waitingFor == "/3/track#" { unansweredTrackStep = mark }
            return nil
        }
        if waitingFor == "/3/track#" {
            // A step lands as two datagrams: track# first, the name later. Adjacent names differ
            // (names are unique), so every step resends the name; the step is complete only when
            // its own name has arrived, never the previous step's late one.
            guard await link.echo("/3/trackname", after: mark, timeoutMs: echoWait + host.latencyBoundMs) != nil
            else { unansweredTrackStep = mark; return nil }
            trackMark = mark
        }
        let remaining = host.latencyBoundMs - (await link.milliseconds() - pressedAt)
        if remaining > 0 { await link.pause(milliseconds: remaining) }
        await quiet(after: mark)
        return mark
    }

    private func pressOnce(_ address: String, onPage: Int, waitingFor: String, readOnPage: Int,
                           after mark: UInt64, timeoutMs: Int) async -> (answered: Bool, at: Int) {
        _ = await link.send(address, [.float(1)])
        if onPage != readOnPage { await showPage(readOnPage) }
        let at = await link.milliseconds()
        return (await link.echo(waitingFor, after: mark, timeoutMs: timeoutMs) != nil, at)
    }

    private func logicIsFront() -> Bool {
        guard let bundle = host.frontmostApp()?.bundleID else { return false }
        return LogicProTarget.knownVariants.contains { $0.bundleID == bundle }
    }

    /// Replays the inverse of every move this operation made, newest first.
    private func walkBack() async -> Bool {
        var proved = true
        while let move = undo.popLast() {
            // Out of time, a page is left where it is; the plug-in, the track and the selection still go back.
            if move.echo == "/3/page#", await link.milliseconds() >= parameterDeadlineMs { proved = false; continue }
            if await press(move.address, onPage: move.page, waitingFor: move.echo, readOnPage: 3, mustMove: true) == nil { proved = false }
        }
        // The selection is restored by position, not only by replaying the recorded steps.
        guard let origin = originTrackNumber else { return proved }
        // Only page 3 reports the position it is compared with.
        await showPage(3)
        // A step Logic did not answer in time may still land: give it the full step window first.
        if let step = unansweredTrackStep {
            _ = await link.echo("/3/track#", after: step, timeoutMs: host.echoTimeoutMs * 4 + host.latencyBoundMs)
        }
        await quiet(after: await link.sequence())
        for _ in 0..<256 {
            guard let now = await latestNumber("/3/track#").map({ Int($0) }) else { return false }
            if now == origin { return proved }
            guard await press(now < origin ? "/3/track+" : "/3/track-", onPage: 3, waitingFor: "/3/track#",
                              readOnPage: 3, mustMove: true) != nil else { return false }
        }
        return false
    }

    /// Closes the editor windows this operation's insert focus press made Logic open (LB-45).
    /// After a press, waits up to `editorOpenMs` for Logic to open it: the window lands after the
    /// surface's echo. True when no window this operation opened is left.
    private func closeOpenedEditors() async -> Bool {
        guard host.watchEditorWindows != nil else { return true }
        guard let watch = editorWatch, !editorWatchFailed else { return false }
        if focusPressed {
            let deadline = focusPressedAt + host.editorOpenMs
            while (await watch.opened() ?? 0) == 0, await link.milliseconds() < deadline { await link.pause(milliseconds: 50) }
        }
        guard let opened = await watch.opened() else { return false }
        return opened == 0 ? true : await watch.closeOpened()
    }

    /// Before the operation's first track step: the Arrange headers read through AX, and the track
    /// the surface is on. What the walk-back is measured against.
    private func noteTrackStep() async {
        guard !surfaceTrackMoved else { return }
        if let runtime = ControlSelection.selectRuntime { ControlSelection.regions?.capture(runtime) }
        surfaceTrackMoved = true
        surfaceTrackBefore = await latestNumber("/3/track#").map { Int($0) }
        arrangeBefore = await readArrange()
    }

    private func readArrange() async -> ArrangeRead? {
        guard let selected = await host.selectedTracks?(), let names = await host.trackNames() else { return nil }
        return ArrangeRead(selected: selected, names: names)
    }

    /// The headers follow a surface step within 0.1 s (LB-51); this is the bound a restore is polled for.
    static let arrangeSettleMs = 400

    /// The Arrange selection is back where it was before the first track step: the surface names its
    /// start track, and a new AX read of the headers equals the one taken then, selection and names.
    /// Never read from the poller's cache, which is seconds old.
    private func arrangeSelectionRestored() async -> Bool {
        guard host.selectedTracks != nil, surfaceTrackMoved else { return true }
        guard let before = arrangeBefore else {
            arrangeUnprovedReason = "the Arrange selection could not be read before the first track step"
            return false
        }
        guard let start = surfaceTrackBefore, await latestNumber("/3/track#").map({ Int($0) }) == start,
              let name = before.names[start - 1], await latestText("/3/trackname") == name else {
            arrangeUnprovedReason = "the surface does not name the track it started on"
            return false
        }
        let deadline = await link.milliseconds() + Self.arrangeSettleMs
        while true {
            let now = await readArrange()
            arrangeSelectionObserved = now?.selected
            if now == before { return true }
            if await link.milliseconds() >= deadline {
                arrangeUnprovedReason = now == nil ? "the Arrange selection could not be read after the walk back"
                    : now?.names != before.names ? "the track list changed during the operation"
                    : "the Arrange selection is not the one read before the first track step"
                return false
            }
            await link.pause(milliseconds: 20)
        }
    }

    private func arrangeUnverified() -> [String: Any] {
        ["navigation_restored": false, "navigation_restore": "unverified",
         "arrange_selection_expected": arrangeBefore.map { $0.selected as Any } ?? NSNull(),
         "arrange_selection_observed": arrangeSelectionObserved.map { $0 as Any } ?? NSNull(),
         "navigation_restore_reason": arrangeUnprovedReason ?? "the surface's own position could not be proved restored"]
    }

    /// Waits until Logic has sent nothing for `quietMs`, at most `echoTimeoutMs` beyond `after`.
    func quiet(after mark: UInt64) async {
        let deadline = await link.milliseconds() + host.echoTimeoutMs + host.quietMs
        var last = await link.sequence()
        var lastChange = await link.milliseconds()
        while await link.milliseconds() < deadline {
            await link.pause(milliseconds: max(1, host.quietMs / 4))
            let now = await link.sequence()
            if now != last {
                last = now
                lastChange = await link.milliseconds()
            } else if await link.milliseconds() - lastChange >= host.quietMs {
                return
            }
        }
    }

    func isFresh(_ address: String, since mark: UInt64) async -> Bool {
        (await link.latest(address)?.sequence ?? 0) > mark
    }

    func showPage(_ number: Int, force: Bool = false) async {
        guard force || page != number else { return }
        _ = await link.send("/\(number)", [])
        page = number
        logicWasFrontAtPage = logicIsFront()
        await link.pause(milliseconds: host.pageSettleMs)
    }

    func latestText(_ address: String) async -> String? {
        #if DEBUG
        LanguageTrace.compared("control surface display")
        #endif
        guard let text = await link.latest(address)?.arguments.first?.text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func trackNumber(_ argument: OSCArgument) -> Int? {
        let number: Int?
        switch argument {
        case .bool: return nil
        case .string(let text): number = Int(text)
        default: number = argument.number.flatMap({ Int(exactly: $0) })
        }
        guard let number, number > 0, number <= Int(Int32.max) else { return nil }
        return number
    }

    private func pluginTrackAgrees(_ number: Int) async -> Bool {
        guard let echo = await link.latest("/4/track#") else { return true }
        return echo.arguments.first.flatMap(Self.trackNumber) == number
    }

    func latestNumber(_ address: String) async -> Double? {
        guard let argument = await link.latest(address)?.arguments.first else { return nil }
        if address == "/3/track#" { return Self.trackNumber(argument).map { Double($0) } }
        return argument.number ?? argument.text.flatMap(OSCDisplayValue.number)
    }

    /// The plug-in's name without the bypass mark and without the channel-format suffix Logic 13
    /// appends in `/3/pluginname` ("Compressor (s/s)", LB-41); `insertnameN` carries neither.
    static func unbypassedName(_ name: String) -> String {
        let bare = name.hasPrefix("*") ? String(name.dropFirst()) : name
        guard let range = bare.range(of: #"\s*\((m|s)(\s*(/|->|→)\s*(m|s))?\)$"#, options: .regularExpression)
        else { return bare }
        return String(bare[..<range.lowerBound])
    }

    static func pluginID(forSurfaceName name: String) -> String? {
        VerifiedPluginCatalog.pluginID(forObservedName: unbypassedName(name))
    }

    static func normalizedName(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }

    // MARK: - Envelopes

    func stateAExtras(_ operation: String, identity: [String: Any], extras: [String: Any]) -> [String: Any] {
        var result = extras
        result["operation"] = operation
        result["target_identity"] = identity
        result["write_source"] = "osc_surface"
        result["verify_source"] = "osc_echo"
        return result
    }

    func refuse(_ operation: String, _ detail: String) -> ChannelResult {
        .notSent(HonestContract.encodeStateC(
            error: .surfaceNotApplicable, hint: detail,
            extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "write_attempted": false]
        ))
    }

    /// The write went out and Logic's own reading is not the requested value.
    func mismatch(_ operation: String, identity: [String: Any], detail: String, restored: Bool,
                          extras: [String: Any] = [:]) -> ChannelResult {
        var fields = extras
        fields["operation"] = operation
        fields["channel"] = ChannelID.osc.rawValue
        fields["target_identity"] = identity
        fields["write_attempted"] = true
        fields["restored"] = restored
        return .error(HonestContract.encodeStateC(error: .readbackMismatch, hint: detail, extras: fields))
    }

    /// The write may have taken effect and its outcome is unknown: terminal, so no other channel
    /// acts on a state nobody has read.
    func unconfirmed(_ operation: String, identity: [String: Any], detail: String,
                             extras: [String: Any] = [:]) -> ChannelResult {
        var fields = extras
        fields["operation"] = operation
        fields["channel"] = ChannelID.osc.rawValue
        fields["target_identity"] = identity
        fields["write_attempted"] = true
        fields["fallback_unsafe"] = true
        fields["safe_to_retry"] = false
        return .error(HonestContract.encodeStateC(error: .readbackUnavailable, hint: detail, extras: fields))
    }

    static func merging(_ extras: [String: Any], into message: String) -> String {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any] else {
            return message
        }
        for (key, value) in extras { object[key] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return message }
        return text
    }
}

/// The names Logic's surface shows for a catalog parameter. Logic abbreviates on control
/// surfaces, so a parameter missing here is matched by its catalog display name only, and
/// anything that matches no surface slot stays on the Accessibility channel.
enum OSCParameterNames {
    /// pluginID → paramKey → surface names. Add a row only from a live reading of `/3/parnameN`.
    static let measured: [String: [String: [String]]] = [:]

    static func names(pluginID: String, paramKey: String, displayName: String) -> [String] {
        (measured[pluginID]?[paramKey] ?? []) + [displayName]
    }
}
