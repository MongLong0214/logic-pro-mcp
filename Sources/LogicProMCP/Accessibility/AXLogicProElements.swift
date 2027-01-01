import ApplicationServices
import Foundation

/// Logic Pro-specific AX element finders.
/// Navigates from the app root to known UI regions using role/title/structure heuristics.
/// Logic Pro's AX tree structure may change between versions; these are best-effort.
enum AXLogicProElements {
    struct Runtime: @unchecked Sendable {
        let logicProPID: @Sendable () -> pid_t?
        let ax: AXHelpers.Runtime
        let executeAppleScript: @Sendable (String) async -> ChannelResult
        /// A timeout-aware variant for routes whose bounded UI protocol needs more than the
        /// channel default. Test runtimes that only inject `executeAppleScript` automatically
        /// retain control of this seam.
        let executeAppleScriptWithTimeout: @Sendable (String, TimeInterval) async -> ChannelResult
        /// #1016 — the raw on-screen CoreGraphics window list the popup-menu count is taken from.
        /// A seam so a refusal path's menu cleanup can be driven by a fixture; nil means the window
        /// server gave no list, which is unknown, not "no windows".
        let onScreenWindowList: @Sendable () -> [[String: Any]]?
        /// #1016 — the Escape key post the popup-menu cleanup falls back to. A seam so a unit test
        /// reaching that fallback records it instead of typing into whatever app is frontmost.
        let postPopupMenuEscape: @Sendable () -> Void
        /// #942 — the process the accessibility server names as the focused application, read
        /// beside the window list so an application with no window on screen is not missed as the
        /// keyboard's owner (`LogicOnScreenWindows.keyboardOwnerIsLogic`). nil is unread and leaves
        /// the window reading to answer alone. Unlike the two seams above, the default does not
        /// read the live system: a test runtime that does not set it must not depend on whichever
        /// application the machine running the test has focused. `.production` sets it.
        let focusedPIDReader: (@Sendable () -> pid_t?)?
        var focusedApplicationPID: @Sendable () -> pid_t? { focusedPIDReader ?? { nil } }
        /// #1084: nil in ordinary fake runtimes; production explicitly supplies its live probe.
        let observeFrontmost: (@Sendable () -> ProcessUtils.KeyboardOwnershipObservation)?
        /// Capture metadata for the exact observed PID; fake runtimes remain unknown by default.
        let observeHost: @Sendable (pid_t) -> ProcessUtils.LogicHostObservation?
        /// Which actuation rungs this process and document were observed to ignore. Production
        /// shares one; every other runtime starts with its own empty one.
        let rungMemory: TrackRungMemory
        /// The modifier keys that are down now. Only the live runtime looks at the real keyboard.
        var modifiersDown: @Sendable () -> CGEventFlags = { [] }

        init(
            logicProPID: @escaping @Sendable () -> pid_t?,
            ax: AXHelpers.Runtime,
            executeAppleScript: @escaping @Sendable (String) async -> ChannelResult = {
                await AppleScriptChannel.executeAppleScript($0)
            },
            executeAppleScriptWithTimeout: (@Sendable (String, TimeInterval) async -> ChannelResult)? = nil,
            onScreenWindowList: @escaping @Sendable () -> [[String: Any]]? = Runtime.liveOnScreenWindowList,
            postPopupMenuEscape: @escaping @Sendable () -> Void = Runtime.livePostPopupMenuEscape,
            focusedApplicationPID: (@Sendable () -> pid_t?)? = nil,
            observeFrontmost: (@Sendable () -> ProcessUtils.KeyboardOwnershipObservation)? = nil,
            observeHost: @escaping @Sendable (pid_t) -> ProcessUtils.LogicHostObservation? = { _ in nil },
            rungMemory: TrackRungMemory = TrackRungMemory()
        ) {
            self.logicProPID = logicProPID
            self.ax = ax
            self.executeAppleScript = executeAppleScript
            self.executeAppleScriptWithTimeout = executeAppleScriptWithTimeout ?? { script, _ in
                await executeAppleScript(script)
            }
            self.onScreenWindowList = onScreenWindowList
            self.postPopupMenuEscape = postPopupMenuEscape
            self.focusedPIDReader = focusedApplicationPID
            self.observeFrontmost = observeFrontmost
            self.observeHost = observeHost
            self.rungMemory = rungMemory
        }

        /// The same runtime with `ax` replaced by `ax.stoppingWhenCancelled()` (#1565 review).
        func stoppingWhenCancelled() -> Runtime { withAX(ax.stoppingWhenCancelled()) }

        /// #1917: the same runtime with every AX request refused once `stop` answers true.
        func stopping(when stop: @escaping @Sendable () -> Bool) -> Runtime { withAX(ax.stopping(when: stop)) }

        func stoppingOnSilence(_ failures: AXHelpers.ReadFailures) -> Runtime {
            withAX(ax.stopping(failures: failures, when: { failures.unanswered || Task.isCancelled }))
        }

        private func withAX(_ ax: AXHelpers.Runtime) -> Runtime {
            var copy = Runtime(
                logicProPID: logicProPID, ax: ax,
                executeAppleScript: executeAppleScript,
                executeAppleScriptWithTimeout: executeAppleScriptWithTimeout,
                onScreenWindowList: onScreenWindowList, postPopupMenuEscape: postPopupMenuEscape,
                focusedApplicationPID: focusedPIDReader, observeFrontmost: observeFrontmost,
                observeHost: observeHost, rungMemory: rungMemory)
            copy.modifiersDown = modifiersDown
            return copy
        }

        /// Logic reads the keys that are down also when it is driven through Accessibility. Measured on 13.0:
        /// an automation mode chosen with Shift, Option or Command held goes to every track, and Shift
        /// turns the selection of one strip into a range.
        private func readingKeyboard() -> Runtime {
            var live = self
            live.modifiersDown = {
                CGEventSource.flagsState(.combinedSessionState).intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
            }
            return live
        }

        static let liveOnScreenWindowList: @Sendable () -> [[String: Any]]? = {
            CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]]
        }

        static let livePostPopupMenuEscape: @Sendable () -> Void = {
            let source = CGEventSource(stateID: .hidSystemState)
            guard let down = LayoutKeyResolver.keyEvent(source: source, usKeyCode: 53, keyDown: true),
                  let up = LayoutKeyResolver.keyEvent(source: source, usKeyCode: 53, keyDown: false) else { return }
            _ = InputGuard.production.postingKey {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                return true
            }
        }

        static let production = Runtime(
            logicProPID: { ProcessUtils.logicProPID() },
            ax: .production,
            executeAppleScript: { await AppleScriptChannel.executeAppleScript($0) },
            executeAppleScriptWithTimeout: { script, timeout in
                await AppleScriptChannel.executeAppleScript(script, timeout: timeout)
            },
            focusedApplicationPID: { ProcessUtils.focusedApplicationPID() },
            observeFrontmost: { ProcessUtils.keyboardOwnershipObservation() },
            observeHost: { ProcessUtils.logicHostObservation(pid: $0) },
            rungMemory: .shared
        ).readingKeyboard()
    }

    /// A status-preserving arrange-window resolution for safety-critical reads.
    ///
    /// `mainWindow()` intentionally remains a best-effort discovery helper for
    /// ordinary UI work. A mutation verification, however, must distinguish an
    /// actual absence from an AX failure and must carry the *same* element into
    /// both its track and sheet reads. In particular, `AXMainWindow` reporting
    /// -25205/-25212 is a structural answer, not permission to call a later,
    /// unrelated `mainWindow()` lookup and combine its answer with this one.
    enum ArrangeWindowRead {
        case found(AXUIElement)
        case absent
        case unreadable
    }

    /// Status-carrying arrange-window resolution for a mutation verdict. This
    /// sits beside the established `ArrangeWindowRead` so existing callers do
    /// not lose their deliberately compact best-effort shape.
    enum ArrangeWindowVerifiedRead {
        case found(AXUIElement)
        case absent
        case unreadable(stage: String, status: String)
    }

    /// Get the root AX element for Logic Pro. Returns nil if not running.
    static func appRoot(runtime: Runtime = .production) -> AXUIElement? {
        guard let pid = runtime.logicProPID() else { return nil }
        return AXHelpers.axApp(pid: pid, runtime: runtime.ax)
    }

    /// Get the main window element.
    ///
    /// v3.1.1 (P1-2) — dialog-resilient lookup. When Logic has a modal dialog
    /// open (file-open panel, Bounce, tempo alert, save sheet, etc.) the
    /// system reports the dialog window as `kAXMainWindowAttribute`. Pre-3.1.1
    /// callers (`getTrackHeaders`, `getMixerArea`, `getControlBar`, …) walked
    /// down from that dialog and saw zero tracks / no transport — which the
    /// StatePoller then wrote into the cache as a phantom "empty project"
    /// state, breaking every track/mixer tool until the dialog was dismissed.
    ///
    /// New behavior:
    ///   1. Read every window via `kAXWindowsAttribute`.
    ///   2. Skip windows whose `AXSubrole` is `AXDialog` / `AXSystemDialog`
    ///      (modal sheets/panels).
    ///   3. Prefer a non-dialog window whose title ends in Logic's localized
    ///      arrange-view suffix (`<project> - Tracks`, `<project> - 트랙`, …).
    ///   4. Otherwise prefer one that contains the track-header rail.
    ///   5. Fall back to the first non-dialog window.
    ///   6. Only fall back to `kAXMainWindowAttribute` if no windows are
    ///      enumerable — preserves test-double behavior that builds a minimal
    ///      AX tree without a windows array.
    static func mainWindow(runtime: Runtime = .production) -> AXUIElement? {
        guard let app = appRoot(runtime: runtime) else { return nil }

        // Step 1 — enumerate all windows (test doubles may not implement this;
        // falls back to legacy mainWindow for those).
        let windows: [AXUIElement] = AXHelpers.getAttribute(
            app, kAXWindowsAttribute, runtime: runtime.ax
        ) ?? []
        guard !windows.isEmpty else {
            return AXHelpers.getAttribute(app, kAXMainWindowAttribute, runtime: runtime.ax)
        }

        if let project = arrangeCandidate(in: windows, runtime: runtime.ax) { return project }
        guard !AXHelpers.walkStopped else { return nil }
        // Preserve the legacy fallback only for callers of mainWindow.
        return AXHelpers.getAttribute(app, kAXMainWindowAttribute, runtime: runtime.ax)
    }

    /// Mixer lookup, track reads and verification must select the same window
    /// from the same census, even when an editor is both main and focused.
    private static func arrangeCandidate(in windows: [AXUIElement], runtime: AXHelpers.Runtime) -> AXUIElement? {
        let candidates = windows.filter { !isDialogWindow($0, runtime: runtime) }
        guard candidates.count > 1 else { return candidates.first }
        // Auxiliary lists can also contain selected AXLayoutItem rows.
        return candidates.first { hasLocalizedArrangeWindowTitle($0, runtime: runtime) }
            ?? candidates.first { hasTrackHeadersGroup($0, runtime: runtime) }
            ?? (AXHelpers.walkStopped ? nil : candidates.first)
    }

    /// #1997 only. AXWindows order alone cannot prove a project change.
    /// An editor or a failed read leaves the last observation intact.
    enum PollWindow { case found(AXUIElement), ambiguous, unavailable }

    static func pollWindow(runtime: Runtime) -> PollWindow {
        guard let app = appRoot(runtime: runtime),
              case .success(.elements(let windows)) = AXHelpers.getAXUIElementArrayRead(
                app, kAXWindowsAttribute as String, runtime: runtime.ax),
              !windows.isEmpty else { return .unavailable }
        let candidates = windows.filter { !isDialogWindow($0, runtime: runtime.ax) }
        let titled = candidates.filter { hasLocalizedArrangeWindowTitle($0, runtime: runtime.ax) }
        let arrange = titled.isEmpty ? candidates : titled
        guard !arrange.isEmpty else { return .unavailable }
        if arrange.count == 1 { return .found(arrange[0]) }
        guard case .success(let observed) = AXHelpers.getAttributeResult(
            app, kAXMainWindowAttribute as String, runtime: runtime.ax
        ) as Result<AXUIElement?, AXHelpers.AXStatusError> else { return .unavailable }
        guard let main = observed else { return .ambiguous }
        let matches = arrange.filter { CFEqual($0, main) }
        if matches.count == 1 { return .found(main) }
        if windows.contains(where: { CFEqual($0, main) }) && matches.isEmpty { return .unavailable }
        return .ambiguous
    }

    /// Resolve the non-dialog arrange candidate once for a verification poll.
    /// The caller carries the returned element to every dependent observation;
    /// it must not re-run `mainWindow()` for a count, sheet scan, or presence
    /// check and accidentally combine three different AX snapshots.
    static func arrangeWindowRead(runtime: Runtime = .production) -> ArrangeWindowRead {
        guard !AXHelpers.walkStopped else { return .unreadable }
        guard let app = appRoot(runtime: runtime) else { return .unreadable }

        switch AXHelpers.getAttributeResult(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) as Result<[AXUIElement]?, AXHelpers.AXStatusError> {
        case .success(.some(let windows)) where !windows.isEmpty:
            let candidate = arrangeCandidate(in: windows, runtime: runtime.ax)
            guard !AXHelpers.walkStopped else { return .unreadable }
            guard let project = candidate else { return .absent }
            return .found(project)
        case .success:
            return directArrangeWindowRead(app: app, runtime: runtime.ax)
        case .failure(let error) where isDefinitiveAXAbsence(error):
            return directArrangeWindowRead(app: app, runtime: runtime.ax)
        case .failure:
            return .unreadable
        }
    }

    /// The status-preserving arrange-window variant used when an unreadable
    /// window list must be reported as a refusal rather than treated like the
    /// legacy `mainWindow()` empty-list fallback. Only AX's definitive absence
    /// statuses (-25205/-25212) permit the direct main-window fallback.
    static func arrangeWindowVerifiedRead(runtime: Runtime = .production) -> ArrangeWindowVerifiedRead {
        guard !AXHelpers.walkStopped else { return .unreadable(stage: "arrange_window", status: "interrupted") }
        guard let app = appRoot(runtime: runtime) else {
            return .unreadable(stage: "app_root", status: "unavailable")
        }

        switch AXHelpers.getAttributeResult(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) as Result<[AXUIElement]?, AXHelpers.AXStatusError> {
        case .success(.some(let windows)) where !windows.isEmpty:
            let candidate = arrangeCandidate(in: windows, runtime: runtime.ax)
            guard !AXHelpers.walkStopped else { return .unreadable(stage: "arrange_window", status: "interrupted") }
            guard let project = candidate else { return .absent }
            return .found(project)
        case .success:
            return directArrangeWindowVerifiedRead(app: app, runtime: runtime.ax)
        case .failure(let error) where error.isDefinitiveAbsence:
            return directArrangeWindowVerifiedRead(app: app, runtime: runtime.ax)
        case .failure(let error):
            return .unreadable(stage: "AXWindows", status: error.diagnosticLabel)
        }
    }

    /// A nonmodal editor may own keyboard focus while the project still owns
    /// the Mixer pane. This proves visibility only, never permission to use a menu.
    static func projectMixerBehindEditor(runtime: Runtime)
        -> (window: AXUIElement, mixer: AXUIElement, editor: AXUIElement)? {
        guard let app = appRoot(runtime: runtime),
              let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute, runtime: runtime.ax),
              case .success(let editors) = pluginEditorWindows(runtime: runtime),
              editors.contains(where: { CFEqual($0, focused) }),
              !isBlockingDialogWindow(focused, runtime: runtime.ax),
              case .found(let project) = arrangeWindowVerifiedRead(runtime: runtime),
              !CFEqual(project, focused),
              case .found(let mixer) = mixerAreaLookup(in: project, runtime: runtime)
        else { return nil }
        return (project, mixer, focused)
    }

    private static func directArrangeWindowRead(
        app: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> ArrangeWindowRead {
        switch AXHelpers.getAttributeResult(
            app, kAXMainWindowAttribute as String, runtime: runtime
        ) as Result<AXUIElement?, AXHelpers.AXStatusError> {
        case .success(.some(let window)):
            return .found(window)
        case .success(.none):
            return .absent
        case .failure(let error) where isDefinitiveAXAbsence(error):
            return .absent
        case .failure:
            return .unreadable
        }
    }

    private static func directArrangeWindowVerifiedRead(
        app: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> ArrangeWindowVerifiedRead {
        switch AXHelpers.getAttributeResult(
            app, kAXMainWindowAttribute as String, runtime: runtime
        ) as Result<AXUIElement?, AXHelpers.AXStatusError> {
        case .success(.some(let window)):
            return .found(window)
        case .success(.none):
            return .absent
        case .failure(let error) where error.isDefinitiveAbsence:
            return .absent
        case .failure(let error):
            return .unreadable(stage: "AXMainWindow", status: error.diagnosticLabel)
        }
    }

    private static func isDefinitiveAXAbsence(_ error: AXHelpers.AXStatusError) -> Bool {
        error.raw == AXError.attributeUnsupported.rawValue || error.raw == AXError.noValue.rawValue
    }

    /// Returns true when a blocking dialog or sheet is present, or when the
    /// scan cannot prove absence. A missing app root and an unreadable
    /// `AXWindows` list are not "no dialog". Subrole-only top-level windows
    /// miss Logic's New Track sheet, which is an `AXChildren` member with
    /// role `AXSheet` on a host whose own `AXModal` is false.
    /// Why the blocking-dialog guard answered as it did (#608).
    ///
    /// Four different conditions all mean "blocked", and three of them are not dialogs at all — they
    /// are the fail-closed defaults for an app root that would not resolve or a windows array that
    /// would not read. Reporting them all as `blocking_dialog_present` sends an operator looking for
    /// a modal that is not on screen, which is how a first-call refusal cost an afternoon.
    enum DialogPresenceReason: String, Sendable {
        case appRootUnresolvable = "app_root_unresolvable"
        case windowsAttributeAbsent = "windows_attribute_absent"
        case windowsAttributeMalformed = "windows_attribute_malformed"
        case windowsReadFailed = "windows_read_failed"
        /// The windows read answered `kAXErrorCannotComplete` twice: the AX messaging to Logic did
        /// not go through. Fail-closed like the rest, but it is a different thing to be told.
        case appNotYetAddressable = "logic_not_yet_addressable"
        /// A window blocked because its children would not read — fail-closed, but nobody saw a dialog.
        case windowChildrenUnreadable = "window_children_unreadable"
        case blockingWindowFound = "blocking_window_found"
        case noBlockingWindow = "no_blocking_window"

        var isBlocked: Bool { self != .noBlockingWindow }
        /// True when this answer is about a dialog, rather than about a read that did not happen.
        var namesAnActualDialog: Bool { self == .blockingWindowFound }
    }

    /// The reason AND the AX status behind it, for callers that publish a refusal.
    ///
    /// `dialogPresenceReason` throws the status away. A refusal that says `windows_read_failed`
    /// without saying WHICH failure sends the next reader to guess between "Logic is not running",
    /// "no Accessibility permission" and the -25204 that this issue is about.
    /// A window whose children would not read blocks, but it is NOT a dialog anyone saw.
    /// Seeing a real modal wins over a failed read, because a modal that was observed is the more
    /// actionable thing to tell the caller.
    private static func summarise(_ findings: [BlockingModalFinding]) -> DialogPresenceReason {
        if findings.contains(where: { $0.isAnActualModal }) { return .blockingWindowFound }
        if findings.contains(where: { $0.isBlocking }) { return .windowChildrenUnreadable }
        return .noBlockingWindow
    }

    /// #1602: `knownAlert` is named from the SAME census that decided the refusal -- the modal
    /// elements that census saw, top-level dialogs and sheets alike -- and only when the reason is
    /// an actually seen modal. A failed read never names an alert.
    static func dialogPresenceDecision(
        runtime: Runtime = .production
    ) -> (reason: DialogPresenceReason, windowsReadError: Int32?, knownAlert: String?) {
        let census = dialogCensus(runtime: runtime)
        return (census.reason, census.windowsReadError, census.knownAlert)
    }

    /// #1602: one census, everything a refusal reports: why it blocked, the named alert, and the
    /// identity of the very modal that alert was read from. A refusal built from this never reads
    /// the screen again, so its message cannot describe a different moment than its decision.
    struct DialogCensus: Sendable {
        let reason: DialogPresenceReason
        let windowsReadError: Int32?
        let knownAlert: String?
        let info: BlockingDialogInfo?
        var unanswered = false
    }

    static func dialogCensus(runtime: Runtime = .production) -> DialogCensus {
        var carried: Int32?
        var alert: String?
        var modal: AXUIElement?
        let reason = dialogPresenceReason(runtime: runtime, windowsReadError: &carried,
                                          knownAlert: &alert, modalSeen: &modal)
        let seen = reason == .blockingWindowFound
        return DialogCensus(reason: reason, windowsReadError: carried,
                            knownAlert: seen ? alert : nil,
                            info: seen ? modal.flatMap { modalInfo($0, runtime: runtime) } : nil)
    }

    /// Identity of one modal element -- dialog window or sheet -- read once.
    static func modalInfo(_ modal: AXUIElement, runtime: Runtime) -> BlockingDialogInfo? {
        guard case .buttons(let buttons) = labeledButtonsRead(of: modal, runtime: runtime.ax) else { return nil }
        let rawTitle = (AXHelpers.getAttribute(modal, kAXTitleAttribute, runtime: runtime.ax) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? dialogStaticTexts(of: modal, runtime: runtime.ax).first ?? "" : rawTitle
        let subrole: String? = AXHelpers.getAttribute(modal, kAXSubroleAttribute, runtime: runtime.ax)
        let role = subrole ?? AXHelpers.getRole(modal, runtime: runtime.ax) ?? (kAXDialogSubrole as String)
        let owningWindow = (mainWindow(runtime: runtime).flatMap {
            AXHelpers.getTitle($0, runtime: runtime.ax)
        } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isProgress = AXHelpers.getChildren(modal, runtime: runtime.ax).contains {
            AXHelpers.getRole($0, runtime: runtime.ax) == kAXProgressIndicatorRole as String
        }
        return BlockingDialogInfo(
            title: title, role: role, owningWindow: owningWindow, buttonTitles: buttons.map(\.title),
            recoveryAction: blockingDialogRecoveryAction(title: title, buttons: buttons.map(\.title)),
            progressText: isProgress ? dialogStaticTexts(of: modal, runtime: runtime.ax).first { $0 != title } ?? title : nil)
    }

    /// Set only while a pre-write gate runs (`DialogGate`), so the production `dialogPresent()` hands
    /// the census it decided on to the refusal instead of the refusal taking a second one.
    final class CensusRecorder: @unchecked Sendable {
        var census: DialogCensus?
        let failures = AXHelpers.ReadFailures()
        @TaskLocal static var current: CensusRecorder?
    }

    static func dialogPresenceReason(
        runtime: Runtime = .production,
        renewingRetiredNonMainWindowCensusAround heldMainWindow: AXUIElement? = nil
    ) -> DialogPresenceReason {
        var ignored: Int32?
        var ignoredAlert: String?
        var ignoredModal: AXUIElement?
        return dialogPresenceReason(runtime: runtime,
            renewingRetiredNonMainWindowCensusAround: heldMainWindow,
            windowsReadError: &ignored, knownAlert: &ignoredAlert, modalSeen: &ignoredModal)
    }

    private static func dialogPresenceReason(
        runtime: Runtime,
        renewingRetiredNonMainWindowCensusAround heldMainWindow: AXUIElement? = nil,
        windowsReadError: inout Int32?,
        knownAlert: inout String?,
        modalSeen: inout AXUIElement?
    ) -> DialogPresenceReason {
        let reason: DialogPresenceReason
        var axError: Int32?
        var alert: String?
        var modal: AXUIElement?
        if let app = appRoot(runtime: runtime) {
            func rereadWindows(failureReason: DialogPresenceReason,
                               previousWindowsError: Int32? = nil,
                               requiring heldWindow: AXUIElement? = nil) -> (DialogPresenceReason, Int32?) {
                AXHelpers.readTiming.pauseBeforeReread()
                switch AXHelpers.getAXUIElementArrayRead(app, kAXWindowsAttribute as String, runtime: runtime.ax) {
                case .success(.elements(let windows)):
                    if let heldWindow,
                       windows.filter({ CFEqual($0, heldWindow) }).count != 1 {
                        return (.windowsReadFailed, previousWindowsError)
                    }
                    let findings = windows.map { blockingModalFinding($0, runtime: runtime.ax) }
                    (alert, modal) = namedModal(findings, runtime: runtime.ax)
                    return (summarise(findings), nil)
                case .success(.absent): return (.windowsAttributeAbsent, previousWindowsError)
                case .success(.malformed): return (.windowsAttributeMalformed, previousWindowsError)
                case .failure(let error): return (failureReason, error.raw)
                }
            }
            switch AXHelpers.getAXUIElementArrayRead(
                app, kAXWindowsAttribute as String, runtime: runtime.ax
            ) {
            case .success(.elements(let windows)):
                let findings = windows.map {
                    (window: $0, finding: blockingModalFinding($0, runtime: runtime.ax))
                }
                // Only an incomplete CannotComplete census gets the one reread.
                // A seen modal or any other failure keeps its original refusal.
                // Start from fresh AXWindows so a newly appeared modal is not
                // hidden behind the original window's successful second read.
                if CensusRecorder.current?.failures.unanswered != true,
                   findings.contains(where: { $0.finding.isRetryableReadFailure }),
                   findings.allSatisfy({ !$0.finding.isBlocking || $0.finding.isRetryableReadFailure }) {
                    (reason, axError) = rereadWindows(failureReason: .windowsReadFailed)
                } else if let heldMainWindow,
                          windows.filter({ CFEqual($0, heldMainWindow) }).count == 1,
                          findings.contains(where: {
                              !CFEqual($0.window, heldMainWindow)
                                  && $0.finding.isRetiredElementReadFailure
                          }),
                          findings.allSatisfy({ row in
                              !row.finding.isBlocking
                                  || (!CFEqual(row.window, heldMainWindow)
                                      && row.finding.isRetiredElementReadFailure)
                          }) {
                    // A held association has already proved this exact main
                    // window, document and focused-window identity. Logic can
                    // leave a separately retired AXWindow in the application
                    // list while closing its own popup. Renew only that complete
                    // read-only modal census: the held main must survive exactly
                    // once, and any modal or unreadable row in the fresh list
                    // still blocks. The ordinary global guard never gets this
                    // exception and continues to refuse retired elements.
                    (reason, axError) = rereadWindows(failureReason: .windowsReadFailed,
                        requiring: heldMainWindow)
                } else {
                    reason = summarise(findings.map(\.finding))
                    (alert, modal) = namedModal(findings.map(\.finding), runtime: runtime.ax)
                }
            case .success(.absent):
                reason = .windowsAttributeAbsent
            case .success(.malformed):
                reason = .windowsAttributeMalformed
            case .failure(let error):
                // #608 measured: the FIRST windows read in a fresh process answers
                // `kAXErrorCannotComplete` (-25204) — the AX messaging to Logic did not go through —
                // and the same read succeeds milliseconds later. Every mutating operation was being
                // refused as `blocking_dialog_present` on a screen holding one ordinary window,
                // 4 trials out of 4.
                //
                // A failed read is not an observation, so re-reading it is not the same as retrying
                // until the answer is convenient: a read that SUCCEEDS is never retried here, whatever
                // it says. Once, and only for this status.
                axError = error.raw
                if error.raw == AXError.cannotComplete.rawValue {
                    (reason, axError) = rereadWindows(failureReason: .appNotYetAddressable,
                        previousWindowsError: error.raw)
                } else {
                    reason = .windowsReadFailed
                }
            }
        } else {
            reason = .appRootUnresolvable
        }
        windowsReadError = axError
        knownAlert = alert
        modalSeen = modal
        return reason
    }

    static func dialogPresent(runtime: Runtime = .production) -> Bool {
        if let recorder = CensusRecorder.current {
            var census = dialogCensus(runtime: runtime.stoppingOnSilence(recorder.failures))
            census.unanswered = recorder.failures.unanswered && !census.reason.namesAnActualDialog
            recorder.census = census
            return census.unanswered || census.reason.isBlocked
        }
        return dialogPresenceReason(runtime: runtime).isBlocked
    }

    /// Why a window counted as blocking — a modal that was SEEN, or a read that did not happen.
    ///
    /// #608: this used to return a bare Bool, so the fail-closed default for an unreadable child was
    /// indistinguishable from an actual dialog. The refusal then reported
    /// `refusal_names_an_actual_dialog: true` for a window whose children would not read, which is
    /// the defect this whole issue is about wearing a different hat: an absence published as an
    /// observation.
    enum BlockingModalFinding {
        case none
        /// The modal element itself -- a dialog window or a sheet -- so the alert it shows is named
        /// from what this census saw rather than from a second read (#1602).
        case sawModal(AXUIElement)
        case readFailed(AXHelpers.AXStatusError)

        var isBlocking: Bool { if case .none = self { return false }; return true }
        var isAnActualModal: Bool { if case .sawModal = self { return true }; return false }
        var isRetryableReadFailure: Bool {
            if case .readFailed(let error) = self { return error.raw == AXError.cannotComplete.rawValue }
            return false
        }
        var isRetiredElementReadFailure: Bool {
            if case .readFailed(let error) = self { return error.raw == AXError.invalidUIElement.rawValue }
            return false
        }
    }

    private static func windowHostsBlockingModal(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        blockingModalFinding(window, runtime: runtime).isBlocking
    }

    /// The doctor already has the windows. Reuse that observation without
    /// requesting dialog titles, button labels or a second window census.
    static func dialogObservation(in windows: [AXUIElement], runtime: AXHelpers.Runtime) -> DialogPresenceReason {
        summarise(windows.map { blockingModalFinding($0, runtime: runtime) })
    }

    private static func isModalGoToPosition(_ window: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        guard let role = AXHelpers.getRole(window, runtime: runtime),
              let title = AXHelpers.getTitle(window, runtime: runtime) else {
            OperationTraceContext.current?.dialogPreflightUnread = "Floating window: AXRole or AXTitle unavailable"
            return false
        }
        guard role == (kAXWindowRole as String),
              AXLocalePolicy.goToPositionDialogTitle.matches(title, mode: .exactStrict) else { return false }
        let modal: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            window, kAXModalAttribute as String, runtime: runtime)
        guard case .success(.some(let value)) = modal, CFGetTypeID(value) == CFBooleanGetTypeID(),
              let flag = value as? Bool else {
            OperationTraceContext.current?.dialogPreflightUnread = "Go To Position: AXModal missing or not Boolean"
            return false
        }
        return flag
    }

    private static func blockingModalFinding(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> BlockingModalFinding {
        // Go To Position is a floating window on Logic 13. Only a positive
        // modal bit and the exact localized title distinguish it from a palette.
        let subrole: String? = AXHelpers.getAttribute(window, kAXSubroleAttribute, runtime: runtime)
        if CensusRecorder.current != nil {
            if subrole == nil {
                OperationTraceContext.current?.dialogPreflightUnread = "Floating window identification: AXSubrole unavailable"
            } else if subrole == (kAXFloatingWindowSubrole as String),
                      isModalGoToPosition(window, runtime: runtime) {
                return .sawModal(window)
            }
        }
        if isBlockingDialogWindow(window, observedSubrole: subrole, runtime: runtime) { return .sawModal(window) }
        switch AXHelpers.childrenResult(window, runtime: runtime) {
        case .failure(let error)
            where error.raw == AXError.attributeUnsupported.rawValue
                || error.raw == AXError.noValue.rawValue:
            return .none
        case .failure(let error):
            Log.info("Blocking-modal census failed: stage=window_children, ax_status=\(error.raw)", subsystem: "ax")
            return .readFailed(error)
        case .success(let children):
            for child in children {
                switch AXHelpers.getAttributeResult(
                    child, kAXRoleAttribute as String, runtime: runtime
                ) as Result<String?, AXHelpers.AXStatusError> {
                case .success(.some(let role)) where role == (kAXSheetRole as String):
                    return .sawModal(child)
                case .failure(let error)
                    where error.raw == AXError.attributeUnsupported.rawValue
                        || error.raw == AXError.noValue.rawValue:
                    continue
                case .failure(let error):
                    Log.info("Blocking-modal census failed: stage=child_role, ax_status=\(error.raw)", subsystem: "ax")
                    return .readFailed(error)
                case .success:
                    continue
                }
            }
            return .none
        }
    }

    /// Identity of a blocking dialog/sheet, for #190 diagnostics: callers refuse
    /// mutations while one is present, and an actionable identity (title, role,
    /// owning window, buttons, recovery action) lets the operator/agent recover
    /// deterministically instead of guessing at a generic `blocking_dialog_present`.
    struct BlockingDialogInfo: Sendable, Equatable {
        let title: String
        let role: String
        let owningWindow: String
        let buttonTitles: [String]
        let recoveryAction: String
        /// What Logic says it is doing, when the dialog is a running task (a bounce, an export): it has a
        /// progress bar.
        var progressText: String?

        /// What is in the way and what the user has to do about it.
        var whatToDo: String {
            if let progressText {
                return "Logic is working (\"\(progressText)\"). Wait until it has finished, or cancel it in Logic."
            }
            let name = title.isEmpty ? "A Logic dialog (\(buttonTitles.joined(separator: ", ")))" : "Logic's window \"\(title)\""
            return "\(name) is open. Finish or cancel it in Logic."
        }
    }

    /// #453: the blocking dialog together with the ELEMENT it was read from and
    /// its titled button elements.
    ///
    /// `BlockingDialogInfo` is `Sendable` and carries only strings, which is what
    /// makes it safe to publish as diagnostics — but it also means a caller that
    /// decides something from it has to find the dialog again to act, and "find
    /// the first AXDialog" evaluated a second time can resolve a DIFFERENT window.
    /// A caller that must act on precisely the window it classified takes this
    /// instead and holds the element, so identity is the element itself rather
    /// than a predicate re-run against whatever is frontmost at click time.
    struct BlockingDialogTarget {
        let element: AXUIElement
        let buttons: [(element: AXUIElement, title: String)]
        let info: BlockingDialogInfo
    }

    static func blockingDialogTarget(runtime: Runtime = .production) -> BlockingDialogTarget? {
        guard let app = appRoot(runtime: runtime) else { return nil }
        let windows: [AXUIElement] = AXHelpers.getAttribute(
            app, kAXWindowsAttribute, runtime: runtime.ax
        ) ?? []
        guard let dialog = windows.first(where: { isBlockingDialogWindow($0, runtime: runtime.ax) }) else {
            return nil
        }
        return blockingDialogTarget(dialog, runtime: runtime)
    }

    /// Build a target from the exact top-level dialog a caller already scanned.
    /// This lets the complete modal reader reuse the normal non-blocking-dialog
    /// exclusions without replacing its classified window with a fresh ordinal
    /// search through `AXWindows`.
    static func blockingDialogTarget(
        _ dialog: AXUIElement,
        runtime: Runtime = .production
    ) -> BlockingDialogTarget? {
        guard isBlockingDialogWindow(dialog, runtime: runtime.ax) else { return nil }
        let subrole: String? = AXHelpers.getAttribute(dialog, kAXSubroleAttribute, runtime: runtime.ax)
        return blockingDialogTarget(
            dialog,
            observedSubrole: subrole,
            runtime: runtime
        )
    }

    /// Build a target from a window whose subrole was already read through a
    /// status-preserving scan. The complete modal reader must not discard that
    /// answer by asking the best-effort API a second time: a transient failure on
    /// the second request must not make an already-observed dialog disappear.
    static func blockingDialogTarget(
        _ dialog: AXUIElement,
        observedSubrole: String?,
        runtime: Runtime = .production
    ) -> BlockingDialogTarget? {
        guard isBlockingModalWindow(
            dialog,
            observedSubrole: observedSubrole,
            runtime: runtime.ax
        ) else { return nil }
        let title = (AXHelpers.getAttribute(dialog, kAXTitleAttribute, runtime: runtime.ax) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let role = observedSubrole ?? (kAXDialogSubrole as String)
        let owningWindow = (mainWindow(runtime: runtime).flatMap {
            AXHelpers.getTitle($0, runtime: runtime.ax)
        } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch titledButtonsRead(of: dialog, runtime: runtime.ax) {
        case .unreadable:
            return nil
        case .buttons(let buttons):
            return BlockingDialogTarget(
                element: dialog,
                buttons: buttons,
                info: BlockingDialogInfo(
                    title: title,
                    role: role,
                    owningWindow: owningWindow,
                    buttonTitles: buttons.map(\.title),
                    recoveryAction: blockingDialogRecoveryAction(title: title, buttons: buttons.map(\.title))
                )
            )
        }
    }

    /// #1602: the known alert among the modals one census saw, top-level dialogs and sheets alike,
    /// so an overload sheet is named even beside an unrelated dialog.
    /// Returns the alert AND the modal it was read from; with no known alert, the first modal seen.
    /// The refusal reports that one modal's identity, so name, title and buttons never mix.
    static func namedModal(
        _ findings: [BlockingModalFinding], runtime: AXHelpers.Runtime
    ) -> (alert: String?, modal: AXUIElement?) {
        var first: AXUIElement?
        for finding in findings {
            guard case .sawModal(let element) = finding else { continue }
            if first == nil { first = element }
            let title: String = AXHelpers.getAttribute(element, kAXTitleAttribute, runtime: runtime) ?? ""
            if let alert = knownAlert(title: title, texts: dialogStaticTexts(of: element, runtime: runtime)) {
                return (alert, element)
            }
        }
        return (nil, first)
    }

    /// #1602: names a known alert from a modal's own text. Logic's System Overload alert has no
    /// identifier; it is identified by two whole lines of one of Apple's rows -- the heading AND the
    /// message beneath it -- each matched exactly as a full line of the modal's text. A prefix is not
    /// identity: `System Overload.mp3 not added` names a file, not the alert.
    static func knownAlert(title: String, texts: [String]) -> String? {
        let lines = Set(([title] + texts)
            .flatMap { $0.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { !$0.isEmpty })
        let named = AXLocalePolicy.systemOverloadAlertText.labels.contains { value in
            let rows = value.split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return rows.count >= 2 && lines.contains(rows[0]) && lines.contains(rows[1])
        }
        return named ? "system_overload" : nil
    }

    /// The values of the dialog's static texts, its own and one `AXGroup` deep. Best effort: this
    /// only names the dialog, it never decides whether one is present, so an unreadable child is skipped.
    static func dialogStaticTexts(of dialog: AXUIElement, runtime: AXHelpers.Runtime) -> [String] {
        var texts: [String] = []
        func collect(_ element: AXUIElement, descend: Bool) {
            guard case .success(let children) = AXHelpers.childrenResult(element, runtime: runtime) else { return }
            for child in children {
                let role = AXHelpers.getRole(child, runtime: runtime)
                if role == (kAXStaticTextRole as String) {
                    let value: String? = AXHelpers.getAttribute(child, kAXValueAttribute, runtime: runtime)
                    if let value, !value.isEmpty { texts.append(value) }
                } else if role == (kAXGroupRole as String), descend {
                    collect(child, descend: false)
                }
            }
        }
        collect(dialog, descend: true)
        return texts
    }

    /// A complete button-set read. A failed child role or title is not "this
    /// child is not a button": dropping it would turn a two-button choice into
    /// a one-button alert. Measured Logic also places sheet/dialog buttons one
    /// `AXGroup` deep, so that group is part of the same candidate set.
    enum TitledButtonsRead {
        case buttons([(element: AXUIElement, title: String)])
        case unreadable
    }

    static func titledButtonsRead(
        of dialog: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> TitledButtonsRead {
        collectTitledButtons(of: dialog, runtime: runtime, descendIntoGroups: true)
    }

    /// Some alerts expose button labels only as AXDescription. Keep the title-only
    /// contract for existing callers that use titles to authorize actions.
    static func labeledButtonsRead(of dialog: AXUIElement, runtime: AXHelpers.Runtime) -> TitledButtonsRead {
        collectTitledButtons(of: dialog, runtime: runtime, descendIntoGroups: true, useDescriptions: true)
    }

    /// The dialog's actionable buttons when the whole candidate set was
    /// readable. An unreadable sibling collapses to an empty list so leftover
    /// callers cannot act on a partial set.
    static func titledButtons(
        of dialog: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> [(element: AXUIElement, title: String)] {
        switch titledButtonsRead(of: dialog, runtime: runtime) {
        case .buttons(let buttons):
            return buttons
        case .unreadable:
            return []
        }
    }

    private static func collectTitledButtons(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime,
        descendIntoGroups: Bool, useDescriptions: Bool = false
    ) -> TitledButtonsRead {
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case .failure(let error)
            where error.raw == AXError.attributeUnsupported.rawValue
                || error.raw == AXError.noValue.rawValue:
            return .buttons([])
        case .failure:
            return .unreadable
        case .success(let observed):
            children = observed
        }
        var buttons: [(element: AXUIElement, title: String)] = []
        for child in children {
            switch AXHelpers.getAttributeResult(
                child, kAXRoleAttribute as String, runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case .failure(let error)
                where error.raw == AXError.attributeUnsupported.rawValue
                    || error.raw == AXError.noValue.rawValue:
                continue
            case .failure:
                return .unreadable
            case .success(.none):
                continue
            case .success(.some(let role)) where role == (kAXButtonRole as String):
                var title = ""
                switch AXHelpers.getAttributeResult(
                    child, kAXTitleAttribute as String, runtime: runtime
                ) as Result<String?, AXHelpers.AXStatusError> {
                case .failure(let error)
                    where error.raw != AXError.attributeUnsupported.rawValue
                        && error.raw != AXError.noValue.rawValue:
                    return .unreadable
                case .failure, .success(.none):
                    break
                case .success(.some(let rawTitle)):
                    title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if title.isEmpty && useDescriptions {
                    title = AXHelpers.getDescription(child, runtime: runtime)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
                if !title.isEmpty { buttons.append((element: child, title: title)) }
            case .success(.some(let role)) where role == (kAXGroupRole as String) && descendIntoGroups:
                switch collectTitledButtons(of: child, runtime: runtime, descendIntoGroups: false,
                                            useDescriptions: useDescriptions) {
                case .unreadable:
                    return .unreadable
                case .buttons(let nested):
                    buttons.append(contentsOf: nested)
                }
            case .success:
                continue
            }
        }
        return .buttons(buttons)
    }

    /// Why `dialogPresent()` answered the way it did (#606).
    ///
    /// This guard is fail-closed: an unreadable windows array, an unreadable child role, or a missing
    /// app root all answer "blocked". That is the right default and a terrible thing to report on its
    /// own — a caller told only `blocking_dialog_present: true` when `blockingDialogInfo()` returns
    /// nil has been refused on the strength of something nobody can name, and is sent looking for a
    /// dialog that may not exist. Measured on 2026-08-19: `project.save_as` refused this way with a
    /// single `AXStandardWindow` on screen and every attribute reading cleanly.
    static func dialogPresenceCensus(runtime: Runtime = .production) -> [String: Any] {
        guard let app = appRoot(runtime: runtime) else {
            return ["reason": "no_app_root", "windows": []]
        }
        switch AXHelpers.getAXUIElementArrayRead(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) {
        case .success(.elements(let windows)):
            var rows: [[String: Any]] = []
            for window in windows {
                let subrole: String? = AXHelpers.getAttribute(
                    window, kAXSubroleAttribute as String, runtime: runtime.ax
                )
                var row: [String: Any] = [
                    "title": AXHelpers.getTitle(window, runtime: runtime.ax) ?? "",
                    "subrole": subrole ?? "<unread>",
                    "is_blocking_dialog": isBlockingDialogWindow(window, runtime: runtime.ax),
                ]
                switch AXHelpers.childrenResult(window, runtime: runtime.ax) {
                case .success(let children):
                    row["children"] = children.count
                    row["sheet_children"] = children.filter {
                        AXHelpers.getRole($0, runtime: runtime.ax) == (kAXSheetRole as String)
                    }.count
                    row["children_with_unreadable_role"] = children.filter {
                        AXHelpers.getRole($0, runtime: runtime.ax) == nil
                    }.count
                case .failure(let error):
                    row["children"] = "<unread: \(error.raw)>"
                }
                rows.append(row)
            }
            return [
                "reason": "windows_read",
                "windows": rows,
                // Re-ask the very question that refused, at census time. If this disagrees with the
                // refusal the guard is not reading what it thinks it is.
                "dialog_present_recheck": dialogPresent(runtime: runtime),
                "recheck_reason": dialogPresenceReason(runtime: runtime).rawValue,
            ]
        case .success(.absent):
            return ["reason": "windows_attribute_absent", "windows": []]
        case .success(.malformed):
            return ["reason": "windows_attribute_malformed", "windows": []]
        case .failure(let error):
            return ["reason": "windows_read_failed", "ax_error": error.raw, "windows": []]
        }
    }

    static func blockingDialogInfo(runtime: Runtime = .production) -> BlockingDialogInfo? {
        // Logic 13 shows Go To Position as a modal floating window. The writes are refused for it, so it is named here too.
        // Only a census with a recorder looks for that window.
        blockingDialogTarget(runtime: runtime)?.info
            ?? CensusRecorder.$current.withValue(CensusRecorder()) { dialogCensus(runtime: runtime).info }
    }

    /// A non-mutating terminal diagnostic for a blocking dialog. The dialog's
    /// controls remain separately observable, but their presence alone does not
    /// establish temporal provenance or cleanup authority.
    private static func blockingDialogRecoveryAction(title: String, buttons: [String]) -> String {
        let identity = title.isEmpty ? "blocking Logic dialog" : "\"\(title)\" Logic dialog"
        let census = buttons.isEmpty
            ? "No dialog controls were enumerated."
            : "\(buttons.count) dialog control(s) were observed and are reported separately."
        return "The observed \(identity) was present at the blocking-dialog census. \(census) "
            + "No dialog control was actuated, and no cleanup authority was inferred."
    }

    /// True when `window` carries an AXSubrole indicating a modal dialog/sheet.
    /// Logic 12 commonly tags Bounce/Save/Open/tempo-alert windows with one of:
    ///   AXDialog, AXSystemDialog, AXFloatingWindow (rare).
    /// We treat the first two as "dialog" — AXFloatingWindow stays a regular
    /// window because Logic uses it for the Library/Mixer detached panes.
    private static func isDialogWindow(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let subrole: String? = AXHelpers.getAttribute(window, kAXSubroleAttribute, runtime: runtime)
        guard let subrole else { return false }
        return subrole == (kAXDialogSubrole as String)
            || subrole == (kAXSystemDialogSubrole as String)
    }

    static func isBlockingDialogWindow(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let subrole: String? = AXHelpers.getAttribute(window, kAXSubroleAttribute, runtime: runtime)
        return isBlockingDialogWindow(window, observedSubrole: subrole, runtime: runtime)
    }

    private static func isBlockingDialogWindow(
        _ window: AXUIElement, observedSubrole subrole: String?, runtime: AXHelpers.Runtime
    ) -> Bool {
        guard subrole == (kAXDialogSubrole as String)
                || subrole == (kAXSystemDialogSubrole as String)
        else { return false }
        // A dialog subrole names the window class, not its modality. Only an
        // explicitly observed CFBoolean false can remove the class-based
        // blocker; failed, absent and malformed reads retain the old refusal.
        let modality: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            window, kAXModalAttribute as String, runtime: runtime
        )
        if case .success(.some(let value)) = modality,
           CFGetTypeID(value) == CFBooleanGetTypeID(),
           (value as? Bool) == false {
            return false
        }
        return isBlockingModalWindow(window, observedSubrole: subrole, runtime: runtime)
    }

    /// Applies the established non-blocking-dialog exclusions to a window whose
    /// modality was determined separately from `AXModal`. `AXSubrole` answers
    /// which modal kind this is; it does not decide whether the window blocks.
    /// A modal floating window has no current exclusion and therefore remains a
    /// blocker rather than being erased by the dialog-only exclusion helpers.
    static func isBlockingModalWindow(
        _ window: AXUIElement,
        observedSubrole: String?,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard observedSubrole == (kAXDialogSubrole as String)
                || observedSubrole == (kAXSystemDialogSubrole as String)
        else { return true }
        return !isKeyboardLayoutOverlayWindow(window, runtime: runtime)
            && !isPluginEditorWindow(window, observedSubrole: observedSubrole, runtime: runtime)
            && !isSmartControlsWindow(window, observedSubrole: observedSubrole, runtime: runtime)
    }

    /// #234: Logic 12.3 tags plugin-EDITOR windows with subrole `AXDialog` and a
    /// title equal to the track name, which tripped the v3.7.2 modal guard on
    /// unrelated ops (`project.save`, `track.select`) while an editor was open.
    /// On 12.2 those windows were plain (non-dialog), so this restores the 12.2
    /// baseline by excluding them for BOTH `dialogPresent` consumers (dispatcher
    /// modal guard AND StatePoller cache lifecycle — PRD D7).
    ///
    /// A plugin editor is told apart from a true modal by Logic's own plugin-
    /// window chrome, required CONJUNCTIVELY — any missing conjunct ⇒ not an
    /// editor ⇒ stays blocking (fail-closed):
    ///   1. subrole `AXDialog` (an `AXSystemDialog` is never an editor);
    ///   2. the window exposes `kAXCloseButtonAttribute` — the locale-neutral
    ///      handle the live 2026-07-04 probe closed the editor through; true
    ///      modal sheets do not carry one. This is the ATTRIBUTE, never the
    ///      child button's localized `desc='close'` text (PRD D4);
    ///   3. a bypass-labeled toggle among the DIRECT children.
    /// A "toggle" is an `AXCheckBox` OR an `AXButton` (any subrole): the editor's
    /// toggle chrome ROLE-FLAPS with window focus on 12.3 — checkbox when the
    /// editor is key, button when it is not (live evidence `axwhy234b.out`,
    /// 2026-07-05: same 'Audio 1' window dumped minutes apart; Logic exposes the
    /// same toggle species as AXButton elsewhere, e.g. strip mute/solo).
    ///
    /// #381: a former conjunct 4 additionally required a compare- OR link-labeled
    /// toggle whose labels were English-only (empty locale `variants`, OQ-1), so a
    /// ko-KR (or any localized) plugin editor — which DOES carry a localized
    /// bypass toggle (`바이패스`) and a close-button
    /// attribute — failed conjunct 4 and was misclassified as BLOCKING, refusing
    /// unrelated ops while the editor was open. Conjunct 4 is dropped; conjunct 3
    /// is simultaneously TIGHTENED from substring to EXACT-field matching, because
    /// a substring bypass match is NOT modal-exclusive: Logic's own Bounce-in-Place
    /// dialog (reachable via `edit.bounce_in_place`) carries a "Bypass Effect
    /// Plug-ins" checkbox whose text CONTAINS "bypass" (adversarial review, #381
    /// B1). The editor's bypass toggle is labeled exactly `bypass`/`바이패스`
    /// (live `axwhy234.out`/`axwhy234b.out`), while the bounce checkbox is a
    /// longer phrase in every locale, so exact matching separates them without
    /// relying on conjunct 2. Honesty note: the premise that genuine modals carry
    /// no `kAXCloseButtonAttribute` is live-verified only for the #234 editor
    /// dumps, NOT for every modal class — conjunct 2 is treated as a narrowing
    /// guard, and the exact bypass label carries the discrimination. The label is
    /// `pluginEditorBypassControl`, MAToolKit's `bypass` row in all ten languages
    /// (#977): until then it carried en/ko/ja only, so an open editor was a
    /// blocking modal on a French, Spanish, Italian or Chinese Logic. A label
    /// outside that row still fails conjunct 3 → stays blocking (fail-closed).
    /// Follows the `isKeyboardLayoutOverlayWindow` exclusion precedent.
    static func isPluginEditorWindow(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let subrole: String? = AXHelpers.getAttribute(window, kAXSubroleAttribute, runtime: runtime)
        return isPluginEditorWindow(window, observedSubrole: subrole, runtime: runtime)
    }

    /// As above, but reuse a caller's status-preserving subrole read.
    static func isPluginEditorWindow(
        _ window: AXUIElement,
        observedSubrole: String?,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard observedSubrole == (kAXDialogSubrole as String) else { return false }

        let closeButton: AXUIElement? = AXHelpers.getAttribute(
            window, kAXCloseButtonAttribute, runtime: runtime
        )
        guard closeButton != nil else { return false }

        // Scan AXCheckBox AND AXButton toggles — the labeled chrome role-flaps
        // with window focus (see doc comment).
        let directToggles = AXHelpers.getChildren(window, runtime: runtime).filter {
            let role = AXHelpers.getRole($0, runtime: runtime) ?? ""
            return role == (kAXCheckBoxRole as String) || role == (kAXButtonRole as String)
        }
        return directToggles.contains { child in
            hasExactLabel(child, matching: AXLocalePolicy.pluginEditorBypassControl, runtime: runtime)
        }
    }

    /// True when ANY single label field (identifier, description, title, help) of
    /// `element` EXACTLY equals one of `labelSet`'s labels (trimmed,
    /// case-insensitive). Deliberately NOT a substring test over the joined
    /// `elementSearchText` aggregate: the non-blocking classifiers use this to
    /// tell chrome toggles labeled exactly `bypass`/`Smart Controls` apart from
    /// modal options that merely CONTAIN those words (e.g. the Bounce-in-Place
    /// dialog's "Bypass Effect Plug-ins" checkbox — #381 adversarial review B1).
    private static func hasExactLabel(
        _ element: AXUIElement,
        matching labelSet: AXLocalePolicy.LabelSet,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        [
            AXHelpers.getIdentifier(element, runtime: runtime),
            AXHelpers.getDescription(element, runtime: runtime),
            AXHelpers.getTitle(element, runtime: runtime),
            AXHelpers.getHelp(element, runtime: runtime)
        ]
        .contains { labelSet.matches($0, mode: .exact) }
    }

    /// #405: Logic 12 tags a Drummer track's "Smart Controls" pane with subrole
    /// `AXDialog` but — UNLIKE a plugin editor — WITHOUT a `kAXCloseButtonAttribute`
    /// (it is docked, not a floating editor), so `isPluginEditorWindow` (which
    /// requires the close-button, conjunct 2) never recognized it and it fell
    /// through to BLOCKING, refusing unrelated ops while the pane was open
    /// (live en-US evidence 2026-07: title `""`, subrole `AXDialog`, direct
    /// children include `Pad Controls`/`Kit Controls` buttons and a `Smart
    /// Controls` toggle, no close button).
    ///
    /// Recognized CONJUNCTIVELY, fail-closed on any missing conjunct:
    ///   1. subrole `AXDialog`;
    ///   2. an EMPTY window title — a NARROWING guard only, NOT the modal
    ///      discriminator: NSAlert-style confirmation dialogs (unsaved-changes,
    ///      delete, overwrite) commonly have an empty `AXTitle` too (their
    ///      headline is an `AXStaticText` child), so an empty title does NOT
    ///      separate a real alert from this pane. It only keeps TITLED windows
    ///      out of this branch;
    ///   3. a toggle among the DIRECT children (checkbox OR button, matching the
    ///      editor role-flap precedent) whose SINGLE label field EXACTLY equals
    ///      `Smart Controls` — this is the SOLE discriminator. Exact-field
    ///      matching (never substring over the joined search text) keeps a
    ///      button that merely mentions the phrase in a longer label or tooltip
    ///      from matching.
    /// The label was English-only until #904 (OQ-1), so a non-EN DMD pane failed
    /// conjunct 3 and STAYED blocking (fail-closed). `pluginWindowSmartControlsControl`
    /// now carries the ten values of Apple's `Smart Controls#acc` row, so a pane in any
    /// language Logic ships passes conjunct 3 on Apple's word; no non-English pane has
    /// been read live. No known modal carries a control labeled exactly `Smart Controls`;
    /// for the other values that was not checked live, and a titled modal is excluded by
    /// conjunct 2 regardless.
    static func isSmartControlsWindow(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let subrole: String? = AXHelpers.getAttribute(window, kAXSubroleAttribute, runtime: runtime)
        return isSmartControlsWindow(window, observedSubrole: subrole, runtime: runtime)
    }

    /// As above, but reuse a caller's status-preserving subrole read.
    static func isSmartControlsWindow(
        _ window: AXUIElement,
        observedSubrole: String?,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard observedSubrole == (kAXDialogSubrole as String) else { return false }

        let title: String = AXHelpers.getAttribute(window, kAXTitleAttribute, runtime: runtime) ?? ""
        guard title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }

        let directToggles = AXHelpers.getChildren(window, runtime: runtime).filter {
            let role = AXHelpers.getRole($0, runtime: runtime) ?? ""
            return role == (kAXCheckBoxRole as String) || role == (kAXButtonRole as String)
        }
        return directToggles.contains { child in
            hasExactLabel(
                child, matching: AXLocalePolicy.pluginWindowSmartControlsControl, runtime: runtime
            )
        }
    }

    private static func isKeyboardLayoutOverlayWindow(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let title: String = AXHelpers.getAttribute(window, kAXTitleAttribute, runtime: runtime) ?? ""
        guard title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let children = AXHelpers.getChildren(window, runtime: runtime)
        guard children.count == 1 else { return false }
        let child = children[0]
        guard AXHelpers.getRole(child, runtime: runtime) == (kAXButtonRole as String) else { return false }
        let description: String = AXHelpers.getAttribute(child, kAXDescriptionAttribute, runtime: runtime) ?? ""
        return description.hasPrefix("com.apple.keylayout.")
    }

    /// True only for Logic's localized arrange-window title shape. Requiring
    /// a non-empty project name prevents a bare view label from becoming an
    /// ownership witness, while using the shared locale policy keeps this
    /// independent of the machine's current UI language.
    static func hasLocalizedArrangeWindowTitle(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let title: String = AXHelpers.getAttribute(
            window, kAXTitleAttribute, runtime: runtime
        ) ?? ""
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return AXLocalePolicy.arrangeWindowTitleSuffix.labels.contains { label in
            let suffix = " - \(label)"
            return normalized.hasSuffix(suffix) && normalized.count > suffix.count
        }
    }

    /// True when `window` contains Logic's track-header rail. Used by
    /// `mainWindow()` to disambiguate the arrange window from auxiliary
    /// non-dialog windows (Library, Mixer detached pane, plugin windows).
    static func hasTrackHeadersGroup(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        trackHeadersLandmark(in: window, runtime: runtime) != nil
    }

    /// The rail's group, judged where it is met; the Mixer is not entered.
    static func trackHeadersLandmark(in window: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
        let found = AXHelpers.landmark(in: window, role: kAXGroupRole as String, maxDepth: 8, runtime: runtime) { group, description in
            if isTrackHeadersGroup(group, runtime: runtime) { return .exact }
            return isMixerLandmark(description) ? .foreign : .none
        }.element
        if let found { UndrawnTrackList.remember(found, in: window) }
        return found ?? UndrawnTrackList.recall(in: window, runtime: runtime)
    }

    /// The group around Logic's Mixer. No track area is inside it.
    static func isMixerLandmark(_ description: String?) -> Bool {
        AXLocalePolicy.mixerNamedElement.containsNormalized(description)
    }

    /// Logic exposes the arrange track-header rail as an AXGroup with writable
    /// `AXSelectedChildren` pointing at its direct `AXLayoutItem` row children.
    /// Prefer that structure over localized text so new Logic languages do not
    /// need a code change just to locate the arrange window.
    // internal (not private): called cross-file from the +Tracks extension (WS3 AC1 split).
    static func isTrackHeadersGroup(
        _ group: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        if hasTrackHeaderSelectionStructure(group, runtime: runtime) {
            return true
        }
        return isTrackHeadersDescription(AXHelpers.getDescription(group, runtime: runtime))
    }

    private static func hasTrackHeaderSelectionStructure(
        _ group: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        // #1606: the selection is read first. Most groups in the window have none, and for them
        // this is one read instead of one per child. The answer is the same: both must hold.
        guard let selectedChildren: [AXUIElement] = AXHelpers.getAttribute(
                group,
                kAXSelectedChildrenAttribute,
                runtime: runtime
              ),
              !selectedChildren.isEmpty
        else {
            return false
        }
        let layoutChildren = AXHelpers.getChildren(group, runtime: runtime).filter {
            AXHelpers.getRole($0, runtime: runtime) == (kAXLayoutItemRole as String)
        }
        return selectedChildren.contains { selected in
            layoutChildren.contains { $0 == selected }
        }
    }

    /// Matcher for Logic's track-header rail description. Logic has shipped
    /// both `Track Headers` and `Tracks header`. This stays as an explicit
    /// compatibility path, but structural detection above is preferred.
    private static func isTrackHeadersDescription(_ description: String?) -> Bool {
        AXLocalePolicy.trackHeadersDescription.containsNormalized(description)
    }

    // MARK: - Arrangement

    /// Find the main arrangement area (the timeline/tracks view).
    static func getArrangementArea(runtime: Runtime = .production) -> AXUIElement? {
        guard let window = mainWindow(runtime: runtime) else { return nil }
        if let area = AXHelpers.findDescendant(
            of: window, role: kAXGroupRole, identifier: "Arrangement", outsideContentTables: true, runtime: runtime.ax
        ) {
            return area
        }
        return AXHelpers.findDescendant(
            of: window, role: kAXScrollAreaRole, identifier: "Arrangement", outsideContentTables: true, runtime: runtime.ax
        )
    }

    // MARK: - Helpers

    // internal (not private): called cross-file from the +Tracks extension (WS3 AC1 split).
    static func findButtonByDescriptionPrefix(
        in element: AXUIElement,
        prefix: String,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> AXUIElement? {
        let buttons = AXHelpers.findAllDescendants(of: element, role: kAXButtonRole, maxDepth: 4, runtime: runtime,
            observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) })
        return buttons.first { button in
            guard let desc = AXHelpers.getDescription(button, runtime: runtime) else { return false }
            return desc.hasPrefix(prefix)
        }
    }

    // internal (not private): called cross-file from the +Transport extension (WS3 AC1 split).

    /// Distinct transport-control families on this container's own controls, false friends excluded.
    ///
    /// Extracted so the composition in `getTransportBar` can ask the CAPABILITY question — "does a
    /// transport control actually live in here" — with the same code that answers it inside
    /// `looksLikeTransportContainer`, rather than a second copy of it. A copied predicate that
    /// drifts from the original is the defect #628 is a census of.
    ///
    /// This is deliberately NOT `looksLikeTransportContainer`: that function's first branch matches
    /// on metadata, so anything described "Control Bar" satisfies it whether or not a single
    /// transport control is inside. Name and capability are different questions, and a caller that
    /// needs to find a button in the thing needs the second one.
    static func transportControlKeywordHits(
        in element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Set<String> {
        let controls = AXHelpers.findAllDescendants(of: element, role: kAXButtonRole, maxDepth: 4, outsideContentTables: true, runtime: runtime)
            + AXHelpers.findAllDescendants(of: element, role: kAXCheckBoxRole, maxDepth: 4, outsideContentTables: true, runtime: runtime)
        return controls.reduce(into: Set<String>()) { hits, control in

            let label = (
                AXHelpers.getDescription(control, runtime: runtime)
                    ?? AXHelpers.getTitle(control, runtime: runtime)
                    ?? ""
            ).lowercased()

            // A label that carries a transport word without being a transport control does not
            // count. Measured: "Catch Playhead" and "Show/Hide Live Loops Grid" alone gave the
            // arrange area the two distinct keywords this rule requires.
            //
            // Written as `if` rather than `guard … else { return }` on purpose: an early `return`
            // here put a `for` and a `return` in the same window, which is the long-hand first-match
            // shape `check-ax-locator-census.py` looks for. It counted both `findAllDescendants`
            // calls above as blind lookups and the budget went 59 -> 61 for a change that added no
            // lookup at all. Restructuring the code is the honest fix; raising a ratchet for a false
            // positive is not, and neither is loosening the detector to accommodate one caller.
            let isFalseFriend = AXLocalePolicy.transportKeywordFalseFriends.containsAny(in: label)
                || AXLocalePolicy.playheadPositionGroupLabel.containsAny(in: label)
                || (AXLocalePolicy.transportRecordControl.containsAny(in: label)
                    && AXLocalePolicy.transportRecordArmExclusion.containsAny(in: label))
            if !isFalseFriend {
                // Synonyms such as Cycle/Loop or Japanese Metronome/Click on one
                // control supply one capability, not two independent transport controls.
                let families: [(String, Bool)] = [
                    ("play", AXLocalePolicy.transportPlayControl.containsAny(in: label)),
                    ("record", AXLocalePolicy.transportRecordControl.containsAny(in: label)),
                    ("cycle", AXLocalePolicy.transportCycleControl.containsAny(in: label)),
                    ("metronome", AXLocalePolicy.transportMetronomeControl.containsAny(in: label)),
                    ("stop", AXLocalePolicy.transportStopControl.containsAny(in: label)),
                    ("rewind", AXLocalePolicy.transportRewindControl.containsAny(in: label)),
                    ("forward", AXLocalePolicy.transportForwardControl.containsAny(in: label))
                ]
                for (family, matches) in families where matches {
                    hits.insert(family)
                }
            }
        }
    }

    static func looksLikeTransportContainer(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let metadata = [
            AXHelpers.getIdentifier(element, runtime: runtime),
            AXHelpers.getTitle(element, runtime: runtime),
            AXHelpers.getDescription(element, runtime: runtime)
        ]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")

        // #60: centralized control-bar metadata + control-keyword token bags
        // (read-only classifiers). Same lowercased `.contains` semantics.
        if AXLocalePolicy.transportContainerMetadata.labels.contains(where: { metadata.contains($0.lowercased()) }) {
            return true
        }

        let controlHits = transportControlKeywordHits(in: element, runtime: runtime)
        if controlHits.count >= 2 {
            return true
        }

        // Reuse the reader's slider authorities and preserve the legacy position/BPM hints.
        let sliderHits = AXHelpers.findAllDescendants(of: element, role: kAXSliderRole, maxDepth: 4, outsideContentTables: true, runtime: runtime).contains { slider in
            let description = AXHelpers.getDescription(slider, runtime: runtime)?.lowercased() ?? ""
            return AXLocalePolicy.tempoSliderLabel.containsAny(in: description)
                || AXLocalePolicy.playheadPositionFieldLabel.containsAny(in: description)
                || AXLocalePolicy.barSliderLabel.containsAny(in: description)
                || AXLocalePolicy.beatSliderLabel.containsAny(in: description)
        }

        let textRoles = [kAXStaticTextRole, kAXTextFieldRole]
        let textHits = textRoles.flatMap {
            AXHelpers.findAllDescendants(of: element, role: $0, maxDepth: 4, outsideContentTables: true, runtime: runtime)
        }.contains { text in
            let description = AXHelpers.getDescription(text, runtime: runtime)?.lowercased() ?? ""
            let value = (AXValueExtractors.extractTextValue(text, runtime: runtime) ?? "").lowercased()
            return AXLocalePolicy.tempoFieldLabel.containsAny(in: description)
                || AXLocalePolicy.playheadPositionFieldLabel.containsAny(in: description)
                || value.contains(AXLocalePolicy.tempoUnitSuffix)
                || value.filter({ $0 == "." }).count >= 2
                || value.contains(":")
        }

        return (controlHits.count >= 1 && (textHits || sliderHits)) || sliderHits
    }
}
